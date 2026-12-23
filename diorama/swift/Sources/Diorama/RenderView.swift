import AppKit
import Metal
import QuartzCore
import simd

/// What one frame is drawn from: the scene, how it wants finishing, its bounced light, and the eye.
struct FrameInput {
    let world: World
    let look: Look
    let gi: GI?
    /// The eye in the window's frame (the world), metres.
    let eye: V3
    /// The off-axis frustum for that eye (offaxis.js): the camera never turns, only this moves.
    let frustum: Frustum
    let time: Float
    /// Low Power: no ambient occlusion.
    let lowPower: Bool
    /// The layers the viewer sees.
    var layers: UInt32 = ~0
}

/// Draws a `World` the way the web version's renderer and post stack do (three.js's WebGLRenderer, gi.js and
/// post.js): the lamps' shadow maps; a frame's share of the light probes and one face of the reflection cube;
/// the scene into a multisampled HDR target with its depth; view-space normals from that depth, ground-truth
/// ambient occlusion at half resolution and its denoise; beauty x AO with the vignette; three.js's
/// UnrealBloomPass; then exposure, ACES tone mapping and sRGB into the output.
final class Renderer {
    private let gpu = GPU.shared

    /// 4 = 4x MSAA, 1 = none (Low Power).
    var sampleCount = 4 { didSet { if sampleCount != oldValue { targets = nil } } }
    /// The governor's scale: the scene is drawn at this fraction of the output's size each way, and scaled up.
    var renderScale: Double = 1
    static let showNaN = CommandLine.arguments.contains("--show-nan")
    /// `--hide shadows,gi,reflections,ao,bloom`: leave parts of the lighting out, to see what each does (and costs).
    static let hidden: Set<String> = {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: "--hide"), i + 1 < a.count else { return [] }
        return Set(a[i + 1].split(separator: ",").map(String.init))
    }()

    private struct Targets {
        let width: Int, height: Int, outWidth: Int, outHeight: Int
        let msaa: MTLTexture?
        let msaaDepth: MTLTexture?
        let scene: MTLTexture
        let depth: MTLTexture
        let normal: MTLTexture
        let ao: MTLTexture
        let aoDenoised: MTLTexture
        let combined: MTLTexture
        let bright: MTLTexture
        let horizontal: [MTLTexture]
        let vertical: [MTLTexture]
        let bloom: MTLTexture
    }

    private var targets: Targets?
    private var slot = 0
    private static let passStride = 256
    private static let maxPasses = 480
    private let passBuffers = FrameRing(length: Renderer.passStride * Renderer.maxPasses)
    private let lightBuffers = FrameRing(length: MemoryLayout<LightsU>.stride)
    private var passCount = 0

    private static let kernelSizes = [3, 5, 7, 9, 11]
    private static let weights: [[Float]] = kernelSizes.map { k in
        (0..<k).map { i in 0.39894 * exp(-0.5 * Float(i * i) / Float(k * k)) / Float(k) }
    }

    // MARK: - Uniform layouts (as the shaders declare them)

    private struct PassU {
        var viewProj: simd_float4x4
        var view: simd_float4x4
        var camera: V4
        var misc: V4
    }

    private struct SpotL {
        var position = V4.zero, direction = V4.zero, color = V4(0, 0, 0, -1), cone = V4.zero
        var shadow = matrix_identity_float4x4
    }

    private struct PointL {
        var position = V4.zero, color = V4(0, 0, 0, -1), params = V4.zero, params2 = V4.zero
    }

    private struct LightsU {
        var spots = (SpotL(), SpotL(), SpotL(), SpotL(), SpotL(), SpotL())
        var points = (PointL(), PointL(), PointL(), PointL())
        var hemiSky = V4.zero, hemiGround = V4.zero, counts = V4.zero
        var giMin = V4.zero, giInvSize = V4.zero, giCounts = V4(1, 1, 1, 0), giParams = V4.zero
        var giEnvPos = V4.zero, giBoxMin = V4.zero, giBoxMax = V4.zero
    }

    private struct DrawU {
        var model: simd_float4x4
        var color: V4
        var emissive: V4
        var material: V4
        var uv: V4
        var extra: V4
    }

    private struct PostU {
        var proj = matrix_identity_float4x4, projInv = matrix_identity_float4x4
        var size = V4.zero, ao = V4.zero, pd = V4.zero, look = V4.zero
    }

    // MARK: - Things bound where a scene has nothing

    private lazy var blankDepthCube: MTLTexture = clearedDepth(cube: true)
    private lazy var blankDepth2D: MTLTexture = clearedDepth(cube: false)
    private lazy var blankCube: MTLTexture = gpu.target(GPU.sceneFormat, width: 1, height: 1, cube: true)
    private lazy var blankVolume: MTLTexture = gpu.target(GPU.sceneFormat, width: 4, height: 1, depth: 2)
    private lazy var white: MTLTexture = gpu.rawTexture([255, 255, 255, 255], width: 1, height: 1)

    private func clearedDepth(cube: Bool) -> MTLTexture {
        let t = gpu.target(GPU.depthFormat, width: 1, height: 1, cube: cube)
        let cb = gpu.queue.makeCommandBuffer()!
        for face in 0..<(cube ? 6 : 1) {
            let pass = MTLRenderPassDescriptor()
            pass.depthAttachment.texture = t
            pass.depthAttachment.slice = face
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 1
            cb.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
        }
        cb.commit()
        cb.waitUntilCompleted()
        return t
    }

    /// three.js's GTAO noise: a 5 x 5 magic square of rotations.
    private lazy var aoNoise: MTLTexture = {
        let n = 5
        var square = [Int](repeating: 0, count: n * n)
        var i = n / 2, j = n - 1
        var num = 1
        while num <= n * n {
            if i == -1 && j == n { j = n - 2; i = 0 } else {
                if j == n { j = 0 }
                if i < 0 { i = n - 1 }
            }
            if square[i * n + j] != 0 { j -= 2; i += 1; continue } else { square[i * n + j] = num; num += 1 }
            j += 1; i -= 1
        }
        var bytes: [UInt8] = []
        for v in square {
            let a = 2 * Double.pi * Double(v) / Double(n * n)
            bytes += [UInt8((cos(a) * 0.5 + 0.5) * 255), UInt8((sin(a) * 0.5 + 0.5) * 255), 127, 255]
        }
        return gpu.rawTexture(bytes, width: n, height: n)
    }()

    /// The denoise's noise: 64 x 64 of white noise (three.js draws its own from simplex noise).
    private lazy var pdNoise: MTLTexture = {
        let rng = Seeded(1234)
        return gpu.rawTexture((0..<(64 * 64 * 4)).map { _ in UInt8(rng.next() * 255) }, width: 64, height: 64)
    }()

    // MARK: - Targets

    private func makeTargets(outWidth: Int, outHeight: Int) -> Targets {
        let w = max(1, Int((Double(outWidth) * renderScale).rounded())), h = max(1, Int((Double(outHeight) * renderScale).rounded()))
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
        // Ambient occlusion at half the resolution: it is a soft thing, and at full size it was a third of the frame at 4K.
        let hw = Int((Double(w) / 2).rounded(.up)), hh = Int((Double(h) / 2).rounded(.up))
        return Targets(
            width: w, height: h, outWidth: outWidth, outHeight: outHeight,
            msaa: msaa ? texture(GPU.sceneFormat, w, h, samples: sampleCount, memoryless: true) : nil,
            msaaDepth: msaa ? texture(GPU.depthFormat, w, h, samples: sampleCount, memoryless: true) : nil,
            scene: texture(GPU.sceneFormat, w, h),
            depth: texture(GPU.depthFormat, w, h),
            normal: texture(.rgba8Unorm, w, h),
            ao: texture(.r8Unorm, hw, hh),
            aoDenoised: texture(.r8Unorm, hw, hh),
            combined: texture(GPU.sceneFormat, w, h),
            bright: texture(GPU.sceneFormat, sizes[0].0, sizes[0].1),
            horizontal: sizes.map { texture(GPU.sceneFormat, $0.0, $0.1) },
            vertical: sizes.map { texture(GPU.sceneFormat, $0.0, $0.1) },
            bloom: texture(GPU.sceneFormat, sizes[0].0, sizes[0].1)
        )
    }

    /// The size the scene is drawn at for an output of this size.
    func renderSize(outWidth: Int, outHeight: Int) -> (Int, Int) {
        (max(1, Int((Double(outWidth) * renderScale).rounded())), max(1, Int((Double(outHeight) * renderScale).rounded())))
    }

    // MARK: - The scene, gathered once a frame

    private struct Item {
        let node: Node
        let model: simd_float4x4
        let position: V3
        let mirrored: Bool
    }

    private var opaque: [Item] = []
    private var transparent: [Item] = []
    private var lights: [(Light, simd_float4x4)] = []
    private var spotSlots: [(Light, simd_float4x4)] = []     // lamps with a shadow map, by slot
    private var pointSlots: [Light] = []
    private var drawBindings = (lights: nil as MTLBuffer?, volume: nil as MTLTexture?, env: nil as MTLTexture?)

    private func gather(_ world: World) {
        opaque.removeAll(keepingCapacity: true)
        transparent.removeAll(keepingCapacity: true)
        lights.removeAll(keepingCapacity: true)
        world.root.traverse { node, m in
            if let l = node as? Light { lights.append((l, m)); return }
            let p = V3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
            if node.draw != nil {
                (node.drawTransparent ? { self.transparent.append($0) } : { self.opaque.append($0) })(Item(node: node, model: m, position: p, mirrored: false))
            } else if node.mesh != nil, let mat = node.material, mat.visible {
                let c0 = V3(m.columns.0.x, m.columns.0.y, m.columns.0.z), c1 = V3(m.columns.1.x, m.columns.1.y, m.columns.1.z)
                let c2 = V3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
                let item = Item(node: node, model: m, position: p, mirrored: c0.dot(c1.cross(c2)) < 0)
                if mat.transparent { transparent.append(item) } else { opaque.append(item) }
            }
        }
    }

    // MARK: - Frame

    /// Every pass of a frame, into `output` (the window's drawable or an offscreen texture).
    func encode(_ f: FrameInput, _ cb: MTLCommandBuffer, output: MTLTexture) {
        let ow = output.width, oh = output.height
        let (w, h) = renderSize(outWidth: ow, outHeight: oh)
        if targets?.outWidth != ow || targets?.outHeight != oh || targets?.width != w || targets?.height != h {
            targets = makeTargets(outWidth: ow, outHeight: oh)
        }
        let t = targets!
        slot = (slot + 1) % FrameRing.count
        passCount = 0
        gather(f.world)

        // The lamps' shadow maps.
        let redraw = f.world.shadowAutoUpdate || f.world.shadowNeedsUpdate
        f.world.shadowNeedsUpdate = false
        let lightsU = writeLights(f, cb, redrawShadows: redraw)
        var lu = lightsU
        lightBuffers[slot].contents().copyMemory(from: &lu, byteCount: MemoryLayout<LightsU>.stride)
        drawBindings = (lightBuffers[slot], f.gi?.front, f.gi?.envFront)

        // A frame's share of the bounced light.
        if let gi = f.gi { updateGI(gi, f, cb) }
        drawBindings.volume = f.gi?.front
        drawBindings.env = f.gi?.envFront

        // The scene, multisampled and resolved into an HDR texture, with its depth.
        let proj = f.frustum.matrix
        let view = simd_float4x4(translation: -f.eye)
        let mainPass = writePass(viewProj: proj * view, view: view, camera: f.eye, time: f.time, kind: 0)
        let p = MTLRenderPassDescriptor()
        let c = p.colorAttachments[0]!
        c.texture = t.msaa ?? t.scene
        if t.msaa != nil { c.resolveTexture = t.scene; c.storeAction = .multisampleResolve } else { c.storeAction = .store }
        c.loadAction = .clear
        let bg = f.world.background
        c.clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1)
        p.depthAttachment.texture = t.msaaDepth ?? t.depth
        if t.msaaDepth != nil {
            p.depthAttachment.resolveTexture = t.depth
            p.depthAttachment.storeAction = .multisampleResolve
            p.depthAttachment.depthResolveFilter = .sample0
        } else {
            p.depthAttachment.storeAction = .store
        }
        p.depthAttachment.loadAction = .clear
        p.depthAttachment.clearDepth = 1
        if let enc = cb.makeRenderCommandEncoder(descriptor: p) {
            drawScene(enc, pass: .main, passOffset: mainPass, layers: f.layers, samples: sampleCount, camera: f.eye, viewProj: proj * view, time: f.time)
            enc.endEncoding()
        }

        // post.js: normals from the depth, ambient occlusion, its denoise, then beauty x AO.
        let ao = f.lowPower || Renderer.hidden.contains("ao") ? nil : f.look.ao
        var pu = PostU()
        pu.proj = proj
        pu.projInv = proj.inverse
        pu.size = V4(Float(t.ao.width), Float(t.ao.height), Float(w), Float(h))
        // radius, distanceExponent 1, thickness 1, scale 1.2; lumaPhi 10, depthPhi 2, normalPhi 3, radius 8.
        pu.ao = V4(ao?.radius ?? 0, 1, 1, 1.2)
        pu.pd = V4(10, 2, 3, 8)
        pu.look = V4(ao?.intensity ?? 0, f.look.vignette, f.look.exposure, Renderer.showNaN ? 1 : 0)
        if ao != nil {
            post(cb, into: t.normal, "normalFragment", format: .rgba8Unorm) { e in
                e.setFragmentTexture(t.depth, index: 0)
                e.setFragmentBytes(&pu, length: MemoryLayout<PostU>.stride, index: 0)
            }
            post(cb, into: t.ao, "gtaoFragment", format: .r8Unorm) { e in
                e.setFragmentTexture(t.depth, index: 0)
                e.setFragmentTexture(t.normal, index: 1)
                e.setFragmentTexture(self.aoNoise, index: 2)
                e.setFragmentSamplerState(self.gpu.nearestRepeatSampler, index: 0)
                e.setFragmentSamplerState(self.gpu.postSampler, index: 1)
                e.setFragmentBytes(&pu, length: MemoryLayout<PostU>.stride, index: 0)
            }
            post(cb, into: t.aoDenoised, "denoiseFragment", format: .r8Unorm) { e in
                e.setFragmentTexture(t.ao, index: 0)
                e.setFragmentTexture(t.depth, index: 1)
                e.setFragmentTexture(t.normal, index: 2)
                e.setFragmentTexture(self.pdNoise, index: 3)
                e.setFragmentSamplerState(self.gpu.nearestRepeatSampler, index: 0)
                e.setFragmentSamplerState(self.gpu.postSampler, index: 1)
                e.setFragmentBytes(&pu, length: MemoryLayout<PostU>.stride, index: 0)
            }
        }
        post(cb, into: t.combined, "combineFragment") { e in
            e.setFragmentTexture(t.scene, index: 0)
            e.setFragmentTexture(ao != nil ? t.aoDenoised : self.white, index: 1)
            e.setFragmentBytes(&pu, length: MemoryLayout<PostU>.stride, index: 0)
        }

        // Bloom: keep what's bright, blur it at five scales, and weight the levels together.
        let bloom = Renderer.hidden.contains("bloom") ? nil : f.look.bloom
        var threshold = V4(bloom?.threshold ?? 1e9, 0, 0, 0)
        if bloom != nil {
            post(cb, into: t.bright, "highPassFragment") { e in
                e.setFragmentTexture(t.combined, index: 0)
                e.setFragmentBytes(&threshold, length: 16, index: 0)
            }
            var input = t.bright
            for i in 0..<5 {
                let target = t.horizontal[i]
                let inv = V2(1 / Float(target.width), 1 / Float(target.height))
                let radius = Float(Renderer.kernelSizes[i])
                var weights = Renderer.weights[i]
                for (dir, src, dst) in [(V2(1, 0), input, t.horizontal[i]), (V2(0, 1), t.horizontal[i], t.vertical[i])] {
                    var params = V4(dir.x * inv.x, dir.y * inv.y, radius, 0)
                    post(cb, into: dst, "blurFragment") { e in
                        e.setFragmentTexture(src, index: 0)
                        e.setFragmentBytes(&params, length: 16, index: 0)
                        e.setFragmentBytes(&weights, length: weights.count * 4, index: 1)
                    }
                }
                input = t.vertical[i]
            }
        }
        let factors: [Float] = [1.0, 0.8, 0.6, 0.4, 0.2].map { x in lerp(x, 1.2 - x, bloom?.radius ?? 0) }
        var f0 = V4(factors[0], factors[1], factors[2], factors[3]), f1 = V4(factors[4], bloom?.strength ?? 0, 0, 0)
        post(cb, into: t.bloom, "bloomCompositeFragment") { e in
            for i in 0..<5 { e.setFragmentTexture(bloom != nil ? t.vertical[i] : self.gpu.blank, index: i) }
            e.setFragmentBytes(&f0, length: 16, index: 0)
            e.setFragmentBytes(&f1, length: 16, index: 1)
        }

        // Scene + bloom, exposed and tone mapped into the output.
        post(cb, into: output, "outputFragment", format: output.pixelFormat) { e in
            e.setFragmentTexture(t.combined, index: 0)
            e.setFragmentTexture(t.bloom, index: 1)
            e.setFragmentBytes(&pu, length: MemoryLayout<PostU>.stride, index: 0)
        }
    }

    // MARK: - Passes

    /// Writes one pass's uniforms into this frame's buffer; returns where.
    private func writePass(viewProj: simd_float4x4, view: simd_float4x4, camera: V3, time: Float, kind: Float) -> Int {
        let offset = min(passCount, Renderer.maxPasses - 1) * Renderer.passStride
        passCount += 1
        var u = PassU(viewProj: viewProj, view: view, camera: V4(camera, 1), misc: V4(time, kind, 0, 0))
        (passBuffers[slot].contents() + offset).copyMemory(from: &u, byteCount: MemoryLayout<PassU>.stride)
        return offset
    }

    private var passesLeft: Int { Renderer.maxPasses - passCount }

    /// The six cameras of a cube map at `p`: a view matrix each, in the cube's face order (see `cubeDir` in the shaders).
    private static func cubeViews(_ p: V3) -> [simd_float4x4] {
        let faces: [(V3, V3)] = [(V3(-1, 0, 0), V3(0, 1, 0)), (V3(1, 0, 0), V3(0, 1, 0)), (V3(0, 1, 0), V3(0, 0, -1)),
                                 (V3(0, -1, 0), V3(0, 0, 1)), (V3(0, 0, 1), V3(0, 1, 0)), (V3(0, 0, -1), V3(0, 1, 0))]
        return faces.map { simd_float4x4(lookAt: p, target: p + $0.0, up: $0.1) }
    }

    /// Fills in the lamps, drawing the shadow maps of those that have one.
    private func writeLights(_ f: FrameInput, _ cb: MTLCommandBuffer, redrawShadows: Bool) -> LightsU {
        var u = LightsU()
        var spots: [SpotL] = [], points: [PointL] = []
        spotSlots.removeAll(keepingCapacity: true)
        pointSlots.removeAll(keepingCapacity: true)
        for (l, m) in lights {
            let pos = V3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
            // A scaled scene scales nothing about a lamp but where it is.
            let c = l.color * l.intensity
            switch l.kind {
            case .hemisphere:
                u.hemiSky += V4(c, 0)
                u.hemiGround += V4(l.groundColor * l.intensity, 0)
            case .spot:
                guard spots.count < Shaders.maxSpots else { continue }
                let target = l.target.worldPosition()
                var s = SpotL()
                s.position = V4(pos, l.distance)
                s.direction = V4((pos - target).normalized, l.decay)
                s.cone = V4(cos(l.angle), cos(l.angle * (1 - l.penumbra)), l.shadowBias, l.shadowNormalBias)
                var shadowSlot: Float = -1
                if l.castShadow && spotSlots.count < Shaders.spotShadows && !Renderer.hidden.contains("shadows") {
                    // three's SpotLightShadow: a camera at the lamp, as wide as its cone.
                    let up: V3 = abs((target - pos).normalized.y) > 0.999 ? V3(0, 0, 1) : V3(0, 1, 0)
                    let view = simd_float4x4(lookAt: pos, target: target, up: up)
                    let proj = simd_float4x4(perspectiveFovY: 2 * l.angle, aspect: 1, near: l.shadowNear, far: l.shadowCameraFar)
                    s.shadow = proj * view
                    shadowSlot = Float(spotSlots.count)
                    spotSlots.append((l, s.shadow))
                    if l.shadowMap == nil || l.shadowMap!.width != l.shadowMapSize || l.shadowMap!.textureType != .type2D {
                        l.shadowMap = gpu.target(GPU.depthFormat, width: l.shadowMapSize, height: l.shadowMapSize)
                        drawShadow(l, cb, views: [(s.shadow, 0)], f: f)
                    } else if redrawShadows {
                        drawShadow(l, cb, views: [(s.shadow, 0)], f: f)
                    }
                }
                s.color = V4(c, shadowSlot)
                spots.append(s)
            case .point:
                guard points.count < Shaders.maxPoints else { continue }
                var p = PointL()
                p.position = V4(pos, l.distance)
                var shadowSlot: Float = -1
                if l.castShadow && pointSlots.count < Shaders.pointShadows && !Renderer.hidden.contains("shadows") {
                    shadowSlot = Float(pointSlots.count)
                    pointSlots.append(l)
                    let fresh = l.shadowMap == nil || l.shadowMap!.width != l.shadowMapSize || l.shadowMap!.textureType != .typeCube
                    if fresh { l.shadowMap = gpu.target(GPU.depthFormat, width: l.shadowMapSize, height: l.shadowMapSize, cube: true) }
                    if fresh || redrawShadows {
                        let proj = simd_float4x4(perspectiveFovY: .pi / 2, aspect: 1, near: l.shadowNear, far: l.shadowCameraFar)
                        drawShadow(l, cb, views: Renderer.cubeViews(pos).enumerated().map { (proj * $0.element, $0.offset) }, f: f)
                    }
                }
                p.color = V4(c, shadowSlot)
                p.params = V4(l.decay, l.shadowBias, l.shadowNormalBias, l.shadowNear)
                p.params2 = V4(l.shadowCameraFar, Float(l.shadowMapSize), 0, 0)
                points.append(p)
            }
        }
        withUnsafeMutableBytes(of: &u.spots) { raw in
            let b = raw.bindMemory(to: SpotL.self)
            for (i, s) in spots.enumerated() { b[i] = s }
        }
        withUnsafeMutableBytes(of: &u.points) { raw in
            let b = raw.bindMemory(to: PointL.self)
            for (i, p) in points.enumerated() { b[i] = p }
        }
        u.counts = V4(Float(spots.count), Float(points.count), 0, 0)
        if let gi = f.gi {
            u.giMin = V4(gi.min, 0)
            u.giInvSize = V4(1 / gi.size.x, 1 / gi.size.y, 1 / gi.size.z, 0)
            u.giCounts = V4(Float(gi.counts.0), Float(gi.counts.1), Float(gi.counts.2), 0)
            u.giParams = V4(gi.bias, Renderer.hidden.contains("gi") ? 0 : gi.giOn, gi.envMip, Renderer.hidden.contains("reflections") ? 0 : gi.giEnvOn)
            u.giEnvPos = V4(gi.envPosition, 0)
            u.giBoxMin = V4(gi.reflectBoxMin, 0)
            u.giBoxMax = V4(gi.reflectBoxMax, 0)
        }
        return u
    }

    /// One lamp's shadow map: depth only, of everything that casts. As three.js does for its filtered
    /// shadows, a one-sided surface is drawn by its far side, which keeps the lit side clear of its own shadow.
    private func drawShadow(_ l: Light, _ cb: MTLCommandBuffer, views: [(simd_float4x4, Int)], f: FrameInput) {
        guard let map = l.shadowMap else { return }
        for (viewProj, face) in views where passesLeft > 0 {
            let offset = writePass(viewProj: viewProj, view: matrix_identity_float4x4, camera: .zero, time: f.time, kind: 3)
            let pass = MTLRenderPassDescriptor()
            pass.depthAttachment.texture = map
            pass.depthAttachment.slice = face
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .store
            pass.depthAttachment.clearDepth = 1
            guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { continue }
            e.setFrontFacing(.counterClockwise)
            e.setDepthStencilState(gpu.depthWrite)
            e.setVertexBuffer(passBuffers[slot], offset: offset, index: 1)
            var instanced: Bool?
            var mirrored = false
            for item in opaque + transparent {
                let node = item.node
                guard node.castShadow, node.layers & f.world.shadowLayers != 0, let mesh = node.mesh, let mat = node.material else { continue }
                let inst = node.instances != nil
                if instanced != inst {
                    e.setRenderPipelineState(gpu.shadowPipeline(inst ? "stdInstancedShadowVertex" : "stdShadowVertex"))
                    instanced = inst
                }
                if item.mirrored != mirrored { mirrored = item.mirrored; e.setFrontFacing(mirrored ? .clockwise : .counterClockwise) }
                e.setCullMode(mat.side == .front ? .front : mat.side == .back ? .back : .none)
                var d = DrawU(model: item.model, color: .zero, emissive: .zero, material: .zero, uv: .zero, extra: .zero)
                e.setVertexBytes(&d, length: MemoryLayout<DrawU>.stride, index: 2)
                if let i = node.instances { e.setVertexBuffer(i.buffer, offset: 0, index: 3) }
                e.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
                e.drawIndexedPrimitives(type: .triangle, indexCount: mesh.count, indexType: .uint32, indexBuffer: mesh.indices,
                                        indexBufferOffset: 0, instanceCount: node.instances?.count ?? 1)
            }
            e.endEncoding()
        }
    }

    /// Draws what is on `layers` into a pass: everything opaque, then what is transparent from the back forward.
    private func drawScene(_ e: MTLRenderCommandEncoder, pass: Pass, passOffset: Int, layers: UInt32, samples: Int, camera: V3,
                           viewProj: simd_float4x4, time: Float) {
        let frame = passBuffers[slot]
        func bindCommon() {
            e.setFrontFacing(.counterClockwise)
            e.setVertexBuffer(frame, offset: passOffset, index: 1)
            e.setFragmentBuffer(frame, offset: passOffset, index: 0)
            e.setFragmentBuffer(drawBindings.lights, offset: 0, index: 2)
            for i in 0..<Shaders.spotShadows { e.setFragmentTexture(i < spotSlots.count ? spotSlots[i].0.shadowMap : blankDepth2D, index: 5 + i) }
            for i in 0..<Shaders.pointShadows { e.setFragmentTexture(i < pointSlots.count ? pointSlots[i].shadowMap : blankDepthCube, index: 9 + i) }
            e.setFragmentTexture(drawBindings.volume ?? blankVolume, index: 12)
            e.setFragmentTexture(drawBindings.env ?? blankCube, index: 13)
            e.setFragmentSamplerState(gpu.repeatSampler, index: 0)
            e.setFragmentSamplerState(gpu.clampSampler, index: 1)
            e.setFragmentSamplerState(gpu.shadowSampler, index: 2)
            e.setFragmentSamplerState(gpu.volumeSampler, index: 3)
        }
        bindCommon()
        let ctx = DrawContext(encoder: e, frame: frame, frameOffset: passOffset, lights: drawBindings.lights!, samples: samples, pass: pass,
                              camera: camera, viewProj: viewProj, time: time)
        var mirrored = false
        func draw(_ item: Item) {
            let node = item.node
            guard node.layers & layers != 0 else { return }
            if let custom = node.draw {
                custom(ctx, item.model)
                bindCommon()
                mirrored = false
                return
            }
            guard let mesh = node.mesh, let mat = node.material else { return }
            let blend: GPU.Blend = !mat.transparent ? .opaque : mat.blending == .additive ? .additive : .alpha
            e.setRenderPipelineState(gpu.pipeline(node.instances != nil ? "stdInstancedVertex" : "stdVertex", "stdFragment", blend: blend,
                                                  samples: samples, alphaToCoverage: mat.alphaToCoverage))
            e.setDepthStencilState(mat.writesDepth ? gpu.depthWrite : gpu.depthTest)
            e.setCullMode(mat.side == .front ? .back : mat.side == .back ? .front : .none)
            if item.mirrored != mirrored { mirrored = item.mirrored; e.setFrontFacing(mirrored ? .clockwise : .counterClockwise) }
            var flags = 0
            let anyMap = mat.map ?? mat.normalMap ?? mat.roughnessMap ?? mat.emissiveMap ?? mat.metalnessMap
            if mat.map != nil { flags |= 1 }
            if node.receiveShadow { flags |= 2 }
            if mat.side != .front { flags |= 4 }
            if let anyMap, !anyMap.repeats { flags |= 8 }
            if mat.unlit { flags |= 16 }
            if mat.normalMap != nil { flags |= 32 }
            if mat.roughnessMap != nil { flags |= 64 }
            if mat.metalnessMap != nil { flags |= 128 }
            if mat.emissiveMap != nil { flags |= 256 }
            if mat.nearLights { flags |= 512 }
            if mat.gi { flags |= 1024 }
            if mat.transparent { flags |= 2048 }
            if mat.alphaToCoverage && samples > 1 { flags |= 4096 }
            var d = DrawU(model: item.model, color: V4(mat.color, mat.opacity), emissive: V4(mat.emissive * mat.emissiveIntensity, 0),
                          material: V4(mat.roughness, mat.metalness, Float(flags), mat.alphaTest),
                          uv: V4(mat.uvRepeat.x, mat.uvRepeat.y, mat.uvOffset.x, mat.uvOffset.y), extra: V4(mat.normalScale.x, mat.normalScale.y, 0, 0))
            e.setVertexBytes(&d, length: MemoryLayout<DrawU>.stride, index: 2)
            e.setFragmentBytes(&d, length: MemoryLayout<DrawU>.stride, index: 1)
            let blank = gpu.blank
            e.setFragmentTexture(mat.map?.texture ?? blank, index: 0)
            e.setFragmentTexture(mat.normalMap?.texture ?? blank, index: 1)
            e.setFragmentTexture(mat.roughnessMap?.texture ?? blank, index: 2)
            e.setFragmentTexture(mat.metalnessMap?.texture ?? blank, index: 3)
            e.setFragmentTexture(mat.emissiveMap?.texture ?? blank, index: 4)
            if let i = node.instances { e.setVertexBuffer(i.buffer, offset: 0, index: 3) }
            e.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
            e.drawIndexedPrimitives(type: .triangle, indexCount: mesh.count, indexType: .uint32, indexBuffer: mesh.indices,
                                    indexBufferOffset: 0, instanceCount: node.instances?.count ?? 1)
        }
        for item in opaque { draw(item) }
        if !transparent.isEmpty {
            let sorted = transparent.enumerated().sorted { a, b in
                if a.element.node.renderOrder != b.element.node.renderOrder { return a.element.node.renderOrder < b.element.node.renderOrder }
                let da = simd_distance_squared(a.element.position, camera), db = simd_distance_squared(b.element.position, camera)
                return da != db ? da > db : a.offset < b.offset
            }
            for (_, item) in sorted { draw(item) }
        }
    }

    // MARK: - gi.js's update: a frame's share of the probes, and one face of the reflection cube

    private func cubePass(_ cb: MTLCommandBuffer, color: MTLTexture, depth: MTLTexture, face: Int, at p: V3, view: simd_float4x4,
                          near: Float, far: Float, layers: UInt32, kind: Pass, f: FrameInput) {
        guard passesLeft > 0 else { return }
        let proj = simd_float4x4(perspectiveFovY: .pi / 2, aspect: 1, near: near, far: far)
        let offset = writePass(viewProj: proj * view, view: view, camera: p, time: f.time, kind: kind == .probe ? 1 : 2)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].slice = face
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let bg = f.world.background
        pass.colorAttachments[0].clearColor = MTLClearColor(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1)
        pass.depthAttachment.texture = depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1
        guard let e = cb.makeRenderCommandEncoder(descriptor: pass) else { return }
        drawScene(e, pass: kind, passOffset: offset, layers: layers, samples: 1, camera: p, viewProj: proj * view, time: f.time)
        e.endEncoding()
    }

    private func mipmaps(_ cb: MTLCommandBuffer, _ t: MTLTexture) {
        guard let blit = cb.makeBlitCommandEncoder() else { return }
        blit.generateMipmaps(for: t)
        blit.endEncoding()
    }

    private func updateGI(_ gi: GI, _ f: FrameInput, _ cb: MTLCommandBuffer) {
        guard let n = gi.take() else { return }
        for _ in 0..<n {
            // Each probe is six small pictures of the scene; leave room for the rest of the frame.
            if passesLeft < 6 + 16 { break }
            let i = gi.cursor
            let p = gi.probePosition(i)
            drawBindings.volume = gi.front
            drawBindings.env = gi.envFront
            for (face, view) in Renderer.cubeViews(p).enumerated() {
                cubePass(cb, color: gi.probeTarget, depth: gi.probeDepth, face: face, at: p, view: view, near: gi.near, far: gi.far,
                         layers: gi.probeLayers, kind: .probe, f: f)
            }
            mipmaps(cb, gi.probeTarget)
            // Reduce the cube to this probe's four texels in the back volume: one texel-sized viewport each.
            let pass = MTLRenderPassDescriptor()
            let (_, _, z) = gi.texel(i, 0)
            pass.colorAttachments[0].texture = gi.back
            pass.colorAttachments[0].depthPlane = z
            pass.colorAttachments[0].loadAction = .load
            pass.colorAttachments[0].storeAction = .store
            if let e = cb.makeRenderCommandEncoder(descriptor: pass) {
                e.setRenderPipelineState(gpu.pipeline("postVertex", "giSHFragment", color: GPU.sceneFormat, depth: false))
                e.setFragmentTexture(gi.probeTarget, index: 0)
                e.setFragmentSamplerState(gpu.volumeSampler, index: 0)
                for c in 0..<4 {
                    let (x, y, _) = gi.texel(i, c)
                    e.setViewport(MTLViewport(originX: Double(x), originY: Double(y), width: 1, height: 1, znear: 0, zfar: 1))
                    e.setScissorRect(MTLScissorRect(x: x, y: y, width: 1, height: 1))
                    var coef = V4(Float(c), 0, 0, 0)
                    e.setFragmentBytes(&coef, length: 16, index: 0)
                    e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
                e.endEncoding()
            }
            gi.advance()
        }
        // The reflection cube: all six faces the first time, then one a frame, swapping after the sixth.
        drawBindings.volume = gi.front
        drawBindings.env = gi.envFront
        let views = Renderer.cubeViews(gi.envPosition)
        func face(_ k: Int) {
            cubePass(cb, color: gi.envTarget, depth: gi.envDepth, face: k, at: gi.envPosition, view: views[k], near: gi.near, far: gi.far,
                     layers: gi.envLayers, kind: .env, f: f)
        }
        if !gi.envPrimed {
            for k in 0..<6 { face(k) }
            mipmaps(cb, gi.envTarget)
            gi.swapEnv()
            gi.envPrimed = true; gi.giEnvOn = 1; gi.envFaceIndex = 0
        } else {
            face(gi.envFaceIndex)
            gi.envFaceIndex += 1
            if gi.envFaceIndex == 6 {
                gi.envFaceIndex = 0
                mipmaps(cb, gi.envTarget) // the mip chain is built once per round, after the last face
                gi.swapEnv()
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
        e.setRenderPipelineState(gpu.pipeline("postVertex", fragment, color: format, depth: false))
        e.setFragmentSamplerState(gpu.postSampler, index: 0)
        bind(e)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
    }

    // MARK: - Offscreen

    private var offscreen: MTLTexture?

    /// Render without a window (the display may be asleep): draw one frame into an offscreen texture and wait
    /// for it. Returns the image if `capture`, and the GPU time.
    func renderOffscreen(_ f: FrameInput, width w: Int, height h: Int, capture: Bool) -> (CGImage?, Double) {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: GPU.drawableFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        if offscreen?.width != w || offscreen?.height != h { offscreen = gpu.device.makeTexture(descriptor: d) }
        let out = offscreen!
        let cb = gpu.queue.makeCommandBuffer()!
        encode(f, cb, output: out)
        var image: CGImage?
        if capture { Renderer.encodeCapture(cb, out) { image = $0 } }
        cb.commit()
        cb.waitUntilCompleted()
        if let error = cb.error { print("Diorama: the frame failed: \(error)") }
        if capture {
            // The capture's completion hops to the main queue; let it run.
            let until = Date().addingTimeInterval(2)
            while image == nil && Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        return (image, cb.gpuEndTime - cb.gpuStartTime)
    }

    static func encodeCapture(_ cb: MTLCommandBuffer, _ tex: MTLTexture, _ capture: @escaping (CGImage?) -> Void) {
        let w = tex.width, h = tex.height, bytesPerRow = w * 4
        guard let buffer = GPU.shared.device.makeBuffer(length: bytesPerRow * h, options: .storageModeShared),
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

/// A Metal-backed view that renders only when asked (once per simulation step), so the frame rate is under
/// our control.
final class RenderView: NSView {
    private let gpu = GPU.shared
    let renderer = Renderer()
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private let inFlight = DispatchSemaphore(value: FrameRing.count)
    private var pendingCapture: ((CGImage?) -> Void)?
    /// `--stats`: log the average GPU time per frame every few seconds.
    static let logStats = CommandLine.arguments.contains("--stats")
    private var statTime: Double = 0
    private var statFrames = 0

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

    private func updateDrawableSize() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    var drawableSize: CGSize { metalLayer.drawableSize }

    /// Read back the next presented frame (used by the `--snapshot` debug flag).
    func captureNextFrame(_ completion: @escaping (CGImage?) -> Void) {
        metalLayer.framebufferOnly = false
        pendingCapture = completion
    }

    func draw(_ f: FrameInput) {
        let size = metalLayer.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        // Don't run more than `FrameRing.count` frames ahead of the GPU.
        guard inFlight.wait(timeout: .now() + 0.1) == .success else { return }
        guard let drawable = metalLayer.nextDrawable(), let cb = gpu.queue.makeCommandBuffer() else {
            inFlight.signal()
            return
        }
        let w = drawable.texture.width, h = drawable.texture.height
        renderer.encode(f, cb, output: drawable.texture)
        if let capture = pendingCapture {
            pendingCapture = nil
            Renderer.encodeCapture(cb, drawable.texture, capture)
        }
        cb.addCompletedHandler { [inFlight, weak self] cb in
            inFlight.signal()
            guard RenderView.logStats else { return }
            let gpuTime = cb.gpuEndTime - cb.gpuStartTime
            DispatchQueue.main.async {
                guard let self else { return }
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
}
