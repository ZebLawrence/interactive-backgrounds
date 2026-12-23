import Metal
import simd

/// The passes a frame is drawn in: the lamps' and the sun's shadow maps (depth only); a room probe's cube
/// faces; the slime's mirror; then the scene itself.
enum Pass { case main, shadow, probe, mirror }

/// three.js's render layers, as the web version uses them: everything is on `main`; the slime surfaces are
/// seen by the main camera and the probes but never by the mirror; the walkway's bars likewise.
struct Layers: OptionSet {
    let rawValue: Int
    static let main = Layers(rawValue: 1)
    static let slime = Layers(rawValue: 2) // SLIME_LAYER
    static let bars = Layers(rawValue: 4) // BAR_LAYER

    func visible(in pass: Pass) -> Bool {
        switch pass {
        case .main, .probe, .shadow: return true
        case .mirror: return contains(.main)
        }
    }
}

/// The textures every lit draw reads, bound once per pass.
struct SharedTextures {
    var sunShadow: MTLTexture
    /// The shadowed lamps' maps: a depth array, one slice per caster.
    var spotShadows: MTLTexture
    /// The room probes: a cube array, each probe a mip chain filtered for rising roughness.
    var probes: MTLTexture
    var ltc1: MTLTexture
    var ltc2: MTLTexture
    var macro: MTLTexture
}

/// What every part of the scene needs to draw itself into a pass.
struct DrawContext {
    let encoder: MTLRenderCommandEncoder
    /// The pass's camera (`Frame` in the shaders), at `frameOffset` in the buffer. In a shadow pass its
    /// `viewProj` is the light's matrix, so the same vertex functions serve both.
    let frame: MTLBuffer
    var frameOffset = 0
    /// The lights (`Lights` in the shaders): the same for every pass of a frame.
    let lights: MTLBuffer
    /// Multisample count of the pass (pipelines must match it).
    let samples: Int
    /// Which of the frames in flight this is, for per-frame buffers.
    let slot: Int
    let pass: Pass
    let shared: SharedTextures
    /// The view mirrors the world (a cube face, the slime's mirror): front faces wind clockwise on screen.
    var mirrored = false
    /// The pass's camera, for culling and sorting.
    var cameraPosition = V3.zero
    var frustum: Frustum? = nil
    /// The colour format of the pass's target (the scene's HDR format unless a module draws elsewhere).
    var colorFormat: MTLPixelFormat = GPU.sceneFormat
    /// In the main pass: the slime's mirror, drawn just before.
    var mirror: MTLTexture? = nil

    var isShadow: Bool { pass == .shadow }

    /// Bind the camera, the lights and the shared textures and samplers: vertex buffer 1 and fragment buffer 0
    /// the frame, fragment buffer 2 the lights; fragment textures 4 the sun's shadow map, 5 the lamps', 6 the
    /// probes, 7 and 8 the area lights' tables, 9 the grime field; samplers 0 repeat, 1 clamp, 2 shadow
    /// compare, 3 bilinear clamp (no mips), 4 trilinear clamp without anisotropy (cubes).
    func bindCommon() {
        let gpu = GPU.shared, e = encoder
        e.setVertexBuffer(frame, offset: frameOffset, index: 1)
        e.setFragmentBuffer(frame, offset: frameOffset, index: 0)
        e.setFragmentSamplerState(gpu.repeatSampler, index: 0)
        e.setFragmentSamplerState(gpu.clampSampler, index: 1)
        if isShadow { return }
        e.setFragmentBuffer(lights, offset: 0, index: 2)
        e.setFragmentTexture(shared.sunShadow, index: 4)
        e.setFragmentTexture(shared.spotShadows, index: 5)
        e.setFragmentTexture(shared.probes, index: 6)
        e.setFragmentTexture(shared.ltc1, index: 7)
        e.setFragmentTexture(shared.ltc2, index: 8)
        e.setFragmentTexture(shared.macro, index: 9)
        e.setFragmentSamplerState(gpu.shadowSampler, index: 2)
        e.setFragmentSamplerState(gpu.postSampler, index: 3)
        e.setFragmentSamplerState(gpu.cubeSampler, index: 4)
    }

    /// Which faces three.js would cull for a material's `side` in this pass. In a shadow pass a front-sided
    /// material draws its back faces (three's default `shadowSide`), which keeps acne off the lit side.
    func cull(_ side: Material.Side) -> MTLCullMode {
        switch side {
        case .double: return .none
        case .front: return (isShadow != mirrored) ? .front : .back
        case .back: return (isShadow != mirrored) ? .back : .front
        }
    }
}

/// A three.js material: MeshPhysicalMaterial / MeshStandardMaterial by default (the scanned sets, with their
/// colour, normal, ORM and height maps), MeshBasicMaterial when `unlit` (the glowing tubes and bulbs), or a
/// module's own shader when `shader` is set.
final class Material {
    enum Side { case front, back, double }

    var name = ""
    /// Linear albedo (multiplies the map).
    var color = V3(1, 1, 1)
    var opacity: Float = 1
    /// Linear emissive colour x intensity.
    var emissive = V3.zero
    var roughness: Float = 1
    var metalness: Float = 0
    var map: MTLTexture?
    var normalMap: MTLTexture?
    /// R ambient occlusion, G roughness, B metalness.
    var ormMap: MTLTexture?
    /// The parallax relief's height field (white = the surface, black = full depth); needs `pomScale` > 0.
    var heightMap: MTLTexture?
    /// Relief depth in metres for a full black-to-white height range (materials.js HEIGHT_SCALE); 0 = none.
    var pomScale: Float = 0
    /// The anti-tiling detrend and the world-space grime field (the level's scanned materials).
    var macro = false
    /// POM_HOLES: the colour map's alpha is open area, drawn as a dark void.
    var holes = false
    /// The maps' transform (three's texture.repeat / offset).
    var repeatUV = V2(1, 1)
    var offsetUV = V2.zero
    var normalScale: Float = 1
    /// GLTFLoader's `normalScale.y = -normalScale.y` (models without tangents).
    var normalFlipY = false
    /// false: the ORM map carries no occlusion in red (glTF models without an occlusion map).
    var aoFromOrm = true
    var side: Side = .front
    /// MeshBasicMaterial: the colour (x map) as is, unlit; values above 1 glow.
    var unlit = false
    var envMapIntensity: Float = 1
    var blend: GPU.Blend = .opaque
    /// nil: opaque materials write depth, blended ones do not.
    var depthWrite: Bool?
    var depthTest = true
    var alphaToCoverage = false
    /// Sample the maps clamped to the edge rather than repeating.
    var clampMaps = false
    /// Drawn with the instance colours of an instanced item multiplied in (three's `instanceColor`).
    var castShadow = true
    /// A module's own shader functions (in `Shaders.source`) in place of the standard ones. The vertex function
    /// takes the same buffers as `pbrVertex` (0 vertices, 1 Frame, 2 ItemParams, 3 instances); `shadowVertex`,
    /// if the item casts shadows with a different shape, replaces `pbrShadowVertex`.
    var vertex: String?
    var instancedVertex: String?
    var fragment: String?
    var shadowVertex: String?
    /// Depth bias toward the camera (three's polygonOffset), in the rasteriser's units.
    var depthBias: Float = 0
    var slopeBias: Float = 0

    init(_ name: String = "") { self.name = name }

    /// `new THREE.MeshStandardMaterial({ color, roughness, metalness, side })` with an sRGB hex colour.
    convenience init(hex: Int, roughness: Float = 1, metalness: Float = 0, side: Side = .front, name: String = "") {
        self.init(name)
        color = linearColor(hex)
        self.roughness = roughness
        self.metalness = metalness
        self.side = side
    }

    /// `new THREE.MeshBasicMaterial({ color })`: `linear` is used as is.
    static func basic(_ linear: V3, name: String = "") -> Material {
        let m = Material(name)
        m.unlit = true
        m.color = linear
        return m
    }

    var transparent: Bool { blend != .opaque }

    func copy() -> Material {
        let m = Material(name)
        m.color = color; m.opacity = opacity; m.emissive = emissive; m.roughness = roughness; m.metalness = metalness
        m.map = map; m.normalMap = normalMap; m.ormMap = ormMap; m.heightMap = heightMap; m.pomScale = pomScale
        m.macro = macro; m.holes = holes; m.repeatUV = repeatUV; m.offsetUV = offsetUV; m.normalScale = normalScale
        m.side = side; m.unlit = unlit; m.envMapIntensity = envMapIntensity; m.blend = blend; m.depthWrite = depthWrite
        m.depthTest = depthTest; m.alphaToCoverage = alphaToCoverage; m.clampMaps = clampMaps; m.castShadow = castShadow
        m.vertex = vertex; m.instancedVertex = instancedVertex; m.fragment = fragment; m.shadowVertex = shadowVertex
        m.depthBias = depthBias; m.slopeBias = slopeBias; m.normalFlipY = normalFlipY; m.aoFromOrm = aoFromOrm
        return m
    }
}

/// An sRGB hex colour (0xRRGGBB) as linear RGB, as `new THREE.Color(hex)` holds it.
func linearColor(_ hex: Int) -> V3 {
    V3(Float(srgbToLinear(Double((hex >> 16) & 255) / 255)), Float(srgbToLinear(Double((hex >> 8) & 255) / 255)), Float(srgbToLinear(Double(hex & 255) / 255)))
}

/// Per-draw parameters (`ItemParams` in the shaders).
struct ItemParams {
    var model: simd_float4x4 = matrix_identity_float4x4
    /// Linear albedo; a = opacity.
    var color: V4 = V4(1, 1, 1, 1)
    /// Linear emissive; w = the probe's reflection strength (envMapIntensity).
    var emissive: V4 = V4(0, 0, 0, 1)
    /// x = roughness, y = metalness, z = flags (`ItemFlags`), w = relief depth in metres.
    var material: V4 = V4(1, 0, 0, 0)
    /// xy = repeat, zw = offset.
    var uv: V4 = V4(1, 1, 0, 0)
    /// x = the room probe's index (-1: none), y = normal scale, z and w = the module's own.
    var extra: V4 = V4(-1, 1, 0, 0)
}

struct ItemFlags: OptionSet {
    let rawValue: Int
    static let map = ItemFlags(rawValue: 1)
    static let normalMap = ItemFlags(rawValue: 2)
    static let ormMap = ItemFlags(rawValue: 4)
    /// Parallax-occlusion relief from the height map.
    static let pom = ItemFlags(rawValue: 8)
    static let holes = ItemFlags(rawValue: 16)
    /// Lit on both faces (the normal flips on the back).
    static let doubleSided = ItemFlags(rawValue: 32)
    /// MeshBasicMaterial: the colour as is.
    static let unlit = ItemFlags(rawValue: 64)
    /// Ruling R22: the sun cannot reach this surface, so its light and shadow lookup are skipped.
    static let noSun = ItemFlags(rawValue: 128)
    static let receiveShadow = ItemFlags(rawValue: 256)
    /// The anti-tiling detrend and grime field.
    static let macro = ItemFlags(rawValue: 512)
    static let clampMaps = ItemFlags(rawValue: 1024)
    /// The ORM map's red channel is not occlusion (a glTF metallic-roughness texture without an occlusion map).
    static let noAO = ItemFlags(rawValue: 2048)
    /// The normal map's green points down the texture (three's GLTFLoader negates normalScale.y for models
    /// without tangents).
    static let normalFlipY = ItemFlags(rawValue: 4096)
}

/// One instance of an instanced item: its transform and a colour multiplier.
struct ItemInstance {
    var model: simd_float4x4
    var color: V4 = V4(1, 1, 1, 1)
}

/// A three.js Mesh: geometry, a material and a transform, plus what the scene keeps in `userData`.
final class Item {
    var name = ""
    var mesh: GPUMesh
    var material: Material
    var model = matrix_identity_float4x4 { didSet { boundsDirty = true } }
    var visible = true
    var castShadow = false
    var receiveShadow = false
    var layers: Layers = .main
    /// three's renderOrder, then distance: transparent items draw back to front after the opaque ones.
    var renderOrder = 0
    /// The sector this mesh belongs to (userData.sector): its room's probe reflects in it.
    var sector: String?
    /// The room probe's index in the cube array (-1 until the probes are baked and handed out).
    var probe = -1
    /// Ruling R22: the sun cannot reach it.
    var noSun = false
    /// Takes no probe at all (the sky, glows).
    var noProbe = false
    /// The geometry on the CPU, for clicks (`World.raycast`) and the sun-reach test; nil if nothing hits it.
    var geometry: MeshData?
    /// What a click on it works (userData.interactive): ("door" | "switch" | "console", id).
    var interactive: (kind: String, id: String)?
    /// userData of the level mesh.
    var surface = "" // "floor", "ceil" or "wall"
    var mat = "" // the sector's family ("steel", "concrete", ..., "window")
    var key = "" // the material key this seed's plan gave it
    var walkway = false
    /// Instances (three's InstancedMesh): nil for a single mesh.
    var instances: MTLBuffer?
    var instanceCount = 1
    /// Bind the module's own buffers and textures before the draw (fragment buffers 3 and up, textures 10 and up,
    /// vertex buffers 4 and up). Called in every pass the item draws in.
    var bind: ((DrawContext, Item) -> Void)?
    /// The module's own per-draw values in `ItemParams.extra.zw`.
    var extra = V2.zero
    /// Local bounding sphere (centre, radius), for culling; a zero radius means never culled.
    var localCenter = V3.zero
    var localRadius: Float = 0
    private var boundsDirty = true
    private var worldCenter = V3.zero
    private var worldRadius: Float = 0

    init(_ mesh: GPUMesh, _ material: Material, name: String = "") {
        self.mesh = mesh
        self.material = material
        self.name = name
    }

    /// A mesh from CPU geometry: uploaded, bounded, and (if `keep`) kept for ray tests.
    convenience init(_ data: MeshData, _ material: Material, name: String = "", keep: Bool = false) {
        self.init(data.upload(), material, name: name)
        setBounds(data)
        if keep { geometry = data }
    }

    func setBounds(_ data: MeshData) {
        guard let first = data.positions.first else { return }
        var lo = first, hi = first
        for p in data.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        localCenter = (lo + hi) / 2
        localRadius = max(simd_length(hi - lo) / 2, 1e-4)
        boundsDirty = true
    }

    /// The bounding sphere in the world (centre, radius); radius 0 = unbounded.
    var bounds: (V3, Float) {
        if boundsDirty {
            boundsDirty = false
            let c = model * V4(localCenter, 1)
            worldCenter = V3(c.x, c.y, c.z)
            let s = max(simd_length(model.columns.0), simd_length(model.columns.1), simd_length(model.columns.2))
            worldRadius = localRadius * s
        }
        return (worldCenter, worldRadius)
    }

    /// Instances from their transforms (and colours); an empty list hides the item.
    func setInstances(_ list: [ItemInstance], bounds: (V3, Float)? = nil) {
        instanceCount = list.count
        instances = list.isEmpty ? nil : GPU.shared.buffer(list)
        if let bounds { localCenter = bounds.0; localRadius = bounds.1 } else { localRadius = 0 }
        boundsDirty = true
    }
}

/// A view frustum's six planes (pointing inward), from a view-projection matrix with Metal's 0...1 depth.
struct Frustum {
    var planes: [V4] = []

    init(_ m: simd_float4x4) {
        let r0 = V4(m.columns.0.x, m.columns.1.x, m.columns.2.x, m.columns.3.x)
        let r1 = V4(m.columns.0.y, m.columns.1.y, m.columns.2.y, m.columns.3.y)
        let r2 = V4(m.columns.0.z, m.columns.1.z, m.columns.2.z, m.columns.3.z)
        let r3 = V4(m.columns.0.w, m.columns.1.w, m.columns.2.w, m.columns.3.w)
        for p in [r3 + r0, r3 - r0, r3 + r1, r3 - r1, r2, r3 - r2] {
            let l = simd_length(V3(p.x, p.y, p.z))
            planes.append(l > 1e-12 ? p / l : p)
        }
    }

    func intersects(_ c: V3, _ r: Float) -> Bool {
        for p in planes where simd_dot(V3(p.x, p.y, p.z), c) + p.w < -r { return false }
        return true
    }
}

/// A hit from `World.raycast`.
struct RayHit {
    var point: V3
    var distance: Float
    var item: Item
    var normal: V3
}

/// The THREE.Scene: every mesh, drawn by the renderer pass by pass.
final class World {
    private(set) var items: [Item] = []
    /// Bumped whenever items are added or removed (the renderer's sorted lists follow it).
    private(set) var version = 0

    @discardableResult func add(_ item: Item) -> Item {
        items.append(item)
        version += 1
        return item
    }

    func add(_ list: [Item]) { list.forEach { add($0) } }

    func remove(_ item: Item) {
        items.removeAll { $0 === item }
        version += 1
    }

    func remove(_ list: [Item]) {
        let gone = Set(list.map { ObjectIdentifier($0) })
        items.removeAll { gone.contains(ObjectIdentifier($0)) }
        version += 1
    }

    /// Draw every item this pass shows: opaque ones first, then blended ones back to front (by renderOrder,
    /// then distance), as three.js sorts them.
    func draw(_ ctx: DrawContext) {
        var opaque: [(Item, Float)] = [], blended: [(Item, Float)] = []
        for it in items where it.visible && it.layers.visible(in: ctx.pass) {
            if ctx.isShadow && !(it.castShadow && it.material.castShadow) { continue }
            let (c, r) = it.bounds
            if r > 0, let f = ctx.frustum, !f.intersects(c, r) { continue }
            if it.material.transparent {
                if ctx.isShadow { continue }
                blended.append((it, simd_distance_squared(c, ctx.cameraPosition)))
            } else {
                // The nearest point of the bounding sphere: nearer surfaces first, so what they hide fails the
                // depth test before its (long) fragment shader runs. three.js sorts opaque objects the same way.
                opaque.append((it, simd_distance(c, ctx.cameraPosition) - r))
            }
        }
        opaque.sort { $0.0.renderOrder != $1.0.renderOrder ? $0.0.renderOrder < $1.0.renderOrder : $0.1 < $1.1 }
        for (it, _) in opaque { Renderer.draw(ctx, it) }
        blended.sort { $0.0.renderOrder != $1.0.renderOrder ? $0.0.renderOrder < $1.0.renderOrder : $0.1 > $1.1 }
        for (it, _) in blended { Renderer.draw(ctx, it) }
    }

    /// The nearest hit of a ray among `targets` (those that keep their geometry), as three's Raycaster on
    /// front-sided meshes: back faces are not hit unless the material is double-sided.
    func raycast(origin o: V3, direction d: V3, far: Float = .infinity, among targets: [Item], anySide: Bool = false) -> RayHit? {
        var best: RayHit?
        for it in targets {
            guard let g = it.geometry else { continue }
            let (c, r) = it.bounds
            if r > 0 {
                // Skip items whose bounding sphere the ray misses.
                let oc = c - o, t = simd_dot(oc, d)
                if simd_length_squared(oc) - t * t > r * r || t < -r || t - r > (best?.distance ?? far) { continue }
            }
            let inv = it.model.inverse
            let lo4 = inv * V4(o, 1), ld4 = inv * V4(d, 0)
            let lo = V3(lo4.x, lo4.y, lo4.z), ld = V3(ld4.x, ld4.y, ld4.z)
            let double = anySide || it.material.side == .double
            for t in stride(from: 0, to: g.indices.count, by: 3) {
                let a = g.positions[Int(g.indices[t])], b = g.positions[Int(g.indices[t + 1])], c2 = g.positions[Int(g.indices[t + 2])]
                let e1 = b - a, e2 = c2 - a
                let p = simd_cross(ld, e2)
                let det = simd_dot(e1, p)
                if double ? abs(det) < 1e-12 : det < 1e-12 { continue }
                let f = 1 / det
                let s = lo - a
                let u = f * simd_dot(s, p)
                if u < 0 || u > 1 { continue }
                let q = simd_cross(s, e1)
                let v = f * simd_dot(ld, q)
                if v < 0 || u + v > 1 { continue }
                let dist = f * simd_dot(e2, q)
                if dist <= 1e-6 || dist >= (best?.distance ?? far) { continue }
                let n4 = it.model * V4(simd_cross(e1, e2), 0)
                best = RayHit(point: o + d * dist, distance: dist, item: it, normal: V3(n4.x, n4.y, n4.z).normalized)
            }
        }
        return best
    }
}

/// Draws items: standard-material ones lit as three.js's MeshPhysicalMaterial lights them (the lamps and
/// strips, the sun, the room probe, parallax relief), unlit ones as they are, a module's own shader with its
/// own bindings. In a shadow pass the same call draws depth only.
enum Renderer {
    static func params(_ it: Item) -> ItemParams {
        let m = it.material
        var flags: ItemFlags = []
        if m.map != nil { flags.insert(.map) }
        if m.normalMap != nil { flags.insert(.normalMap) }
        if m.ormMap != nil { flags.insert(.ormMap) }
        if m.heightMap != nil && m.pomScale > 0 { flags.insert(.pom) }
        if m.holes { flags.insert(.holes) }
        if m.side == .double { flags.insert(.doubleSided) }
        if m.unlit { flags.insert(.unlit) }
        if it.noSun { flags.insert(.noSun) }
        if it.receiveShadow { flags.insert(.receiveShadow) }
        if m.macro { flags.insert(.macro) }
        if m.clampMaps { flags.insert(.clampMaps) }
        if !m.aoFromOrm { flags.insert(.noAO) }
        if m.normalFlipY { flags.insert(.normalFlipY) }
        var p = ItemParams()
        p.model = it.model
        p.color = V4(m.color, m.opacity)
        p.emissive = V4(m.emissive, m.envMapIntensity)
        p.material = V4(m.roughness, m.metalness, Float(flags.rawValue), m.pomScale)
        p.uv = V4(m.repeatUV.x, m.repeatUV.y, m.offsetUV.x, m.offsetUV.y)
        p.extra = V4(it.noProbe ? -1 : Float(it.probe), m.normalScale, it.extra.x, it.extra.y)
        return p
    }

    static func draw(_ ctx: DrawContext, _ it: Item) {
        let gpu = GPU.shared, e = ctx.encoder, m = it.material
        let instanced = it.instances != nil
        if instanced && it.instanceCount == 0 { return }
        if ctx.isShadow {
            let v = m.shadowVertex ?? (instanced ? "pbrInstancedShadowVertex" : "pbrShadowVertex")
            e.setRenderPipelineState(gpu.shadowPipeline(v))
            e.setDepthStencilState(gpu.depthWrite)
        } else {
            let v = instanced ? (m.instancedVertex ?? "pbrInstancedVertex") : (m.vertex ?? "pbrVertex")
            e.setRenderPipelineState(gpu.pipeline(v, m.fragment ?? "pbrFragment", blend: m.blend, samples: ctx.samples,
                                                  color: ctx.colorFormat, alphaToCoverage: m.alphaToCoverage))
            let write = m.depthWrite ?? !m.transparent
            e.setDepthStencilState(!m.depthTest ? gpu.depthNone : (write ? gpu.depthWrite : gpu.depthTest))
        }
        e.setCullMode(ctx.cull(m.side))
        e.setDepthBias(m.depthBias, slopeScale: m.slopeBias, clamp: 0)
        var p = params(it)
        e.setVertexBytes(&p, length: MemoryLayout<ItemParams>.stride, index: 2)
        if let inst = it.instances { e.setVertexBuffer(inst, offset: 0, index: 3) }
        if !ctx.isShadow {
            e.setFragmentBytes(&p, length: MemoryLayout<ItemParams>.stride, index: 1)
            e.setFragmentTexture(m.map ?? gpu.white, index: 0)
            e.setFragmentTexture(m.normalMap ?? gpu.flatNormal, index: 1)
            e.setFragmentTexture(m.ormMap ?? gpu.white, index: 2)
            e.setFragmentTexture(m.heightMap ?? gpu.white, index: 3)
        }
        it.bind?(ctx, it)
        e.setVertexBuffer(it.mesh.vertices, offset: 0, index: 0)
        e.drawIndexedPrimitives(type: .triangle, indexCount: it.mesh.count, indexType: .uint32, indexBuffer: it.mesh.indices,
                                indexBufferOffset: 0, instanceCount: instanced ? it.instanceCount : 1)
    }
}

/// A model matrix from a position, rotation and scale, as an Object3D composes them.
func compose(_ p: V3, _ q: simd_quatf = .identity, _ s: V3 = V3(1, 1, 1)) -> simd_float4x4 {
    simd_float4x4(translation: p) * simd_float4x4(q) * simd_float4x4(scale: s)
}

/// `quatAxis(angle, x, y, z)`.
func quatAxis(_ angle: Float, _ x: Float, _ y: Float, _ z: Float) -> simd_quatf {
    simd_quatf(angle: angle, axis: simd_normalize(V3(x, y, z)))
}

/// `a - b` wrapped into -pi...pi.
func angleDiff(_ a: Float, _ b: Float) -> Float {
    let d = (a - b + .pi).truncatingRemainder(dividingBy: TAU)
    return (d < 0 ? d + TAU : d) - .pi
}

extension simd_quatf {
    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    /// three.js's `Quaternion.setFromEuler` with the given order ("XYZ" by default, "YXZ" for cameras).
    init(euler e: V3, order: String = "XYZ") {
        let qx = simd_quatf(angle: e.x, axis: V3(1, 0, 0))
        let qy = simd_quatf(angle: e.y, axis: V3(0, 1, 0))
        let qz = simd_quatf(angle: e.z, axis: V3(0, 0, 1))
        switch order {
        case "YXZ": self = qy * qx * qz
        case "ZXY": self = qz * qx * qy
        case "ZYX": self = qz * qy * qx
        case "YZX": self = qy * qz * qx
        case "XZY": self = qx * qz * qy
        default: self = qx * qy * qz
        }
    }
}

extension simd_float4x4 {
    /// The point `p` through this transform.
    func point(_ p: V3) -> V3 { let w = self * V4(p, 1); return V3(w.x, w.y, w.z) }
    func direction(_ d: V3) -> V3 { let w = self * V4(d, 0); return V3(w.x, w.y, w.z) }
}

/// A list of floats laid out as a shader struct of float4s and float4x4s (`Frame`, `Lights`).
struct UniformWriter {
    private(set) var floats: [Float] = []

    mutating func matrix(_ m: simd_float4x4) {
        for c in [m.columns.0, m.columns.1, m.columns.2, m.columns.3] { vec(c) }
    }

    mutating func vec(_ v: V4) { floats += [v.x, v.y, v.z, v.w] }
    mutating func vec(_ v: V3, _ w: Float = 0) { floats += [v.x, v.y, v.z, w] }

    func copy(into buffer: MTLBuffer, offset: Int = 0, expecting count: Int) {
        precondition(floats.count == count, "Hangar: uniforms out of step with the shader struct (\(floats.count) floats, expected \(count))")
        floats.withUnsafeBytes { (buffer.contents() + offset).copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }
}
