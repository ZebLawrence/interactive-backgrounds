import Metal
import simd

// The scene graph and the standard material: the parts of three.js the web version's modules are
// written against, small enough to read. A `Node` is an Object3D (and a Mesh when it has a `mesh`
// and a `material`), a `Material` is a MeshStandardMaterial, `Layers` are three's layers, and
// `RenderList` is what three's renderer does with them: one flattened list a frame, drawn into each
// pass that wants it.

// MARK: - Passes and layers

/// The passes a frame is drawn in.
enum Pass {
    /// The picture: everything, multisampled.
    case main
    /// A light's depth map: the sun's, or one of the house lights'.
    case shadow
    /// The land from the camera's mirror image below the sea surface (scene.js: renderReflection).
    case reflection
    /// One face of the cube map the wheelhouse's chrome reflects (pilot.js: renderChromeEnvironment).
    case chrome
}

/// three's layers (shaders.js: LAYER). A camera draws the objects that share a layer with it.
struct Layers: OptionSet {
    let rawValue: Int
    /// Everything the main camera draws.
    static let `default` = Layers(rawValue: 1)
    /// Sea, sky, land, wake: what a reflection or a radar pass may want.
    static let world = Layers(rawValue: 2)
    /// The pilot house: never in an outside pass.
    static let interior = Layers(rawValue: 4)
    /// The sky frame: drawn by every camera, never shadowed.
    static let skyOnly = Layers(rawValue: 8)
    /// What the sea's mirror camera draws: the land.
    static let reflect = Layers(rawValue: 16)

    static let all: Layers = [.default, .world, .interior, .skyOnly, .reflect]
    /// The main camera's layers.
    static let mainCamera: Layers = [.default, .world, .interior, .skyOnly]
}

extension Pass {
    /// The layers this pass's camera has enabled.
    var cameraLayers: Layers {
        switch self {
        case .main, .shadow: return .mainCamera
        case .reflection: return [.reflect]
        case .chrome: return .all
        }
    }
}

// MARK: - The frame's shared uniforms

typealias M4 = simd_float4x4
typealias Tuple4<T> = (T, T, T, T)
typealias Tuple6<T> = (T, T, T, T, T, T)
typealias Tuple8<T> = (T, T, T, T, T, T, T, T)
typealias Tuple9<T> = (T, T, T, T, T, T, T, T, T)

/// `Frame` in the shaders, field for field (only float4x4 and float4, so the layouts agree).
struct FrameData {
    var viewProj = matrix_identity_float4x4
    var view = matrix_identity_float4x4
    var proj = matrix_identity_float4x4
    var invProj = matrix_identity_float4x4
    var camWorld = matrix_identity_float4x4
    var sunShadow = matrix_identity_float4x4
    var houseShadow: Tuple8<M4> = (matrix_identity_float4x4, matrix_identity_float4x4, matrix_identity_float4x4, matrix_identity_float4x4,
                                   matrix_identity_float4x4, matrix_identity_float4x4, matrix_identity_float4x4, matrix_identity_float4x4)
    var reflectVP = matrix_identity_float4x4
    var camera = V4.zero
    var clock = V4.zero
    var sunDir = V4(0, 1, 0, 0)
    var moonDir = V4(0, 1, 0, 0)
    var sunColor = V4.zero
    var moonColor = V4.zero
    var keyDir = V4(0, 1, 0, 0)
    var keyColor = V4.zero
    var skyLight = V4.zero
    var seaBounce = V4.zero
    var haze = V4(1, 14000, 0, 0)
    var weather = V4(0.25, 6, 1, 0)
    var cloud = V4(0.45, 900, 1, 0.3)
    var origin = V4.zero
    var boat = V4.zero
    var wakeFrame = V4(0, 0, 1 / 600, 0)
    var screen = V4(1, 1, 1, 0)
    var hemiSky = V4.zero
    var hemiGround = V4.zero
    var fillSky = V4.zero
    var fillGround = V4.zero
    var dirDir: Tuple4<V4> = (.zero, .zero, .zero, .zero)
    var dirColor: Tuple4<V4> = (.zero, .zero, .zero, .zero)
    var spotPos: Tuple6<V4> = (.zero, .zero, .zero, .zero, .zero, .zero)
    var spotDir: Tuple6<V4> = (.zero, .zero, .zero, .zero, .zero, .zero)
    var spotColor: Tuple6<V4> = (.zero, .zero, .zero, .zero, .zero, .zero)
    var spotCone: Tuple6<V4> = (.zero, .zero, .zero, .zero, .zero, .zero)
    var pointPos: Tuple4<V4> = (.zero, .zero, .zero, .zero)
    var pointColor: Tuple4<V4> = (.zero, .zero, .zero, .zero)
    var shadowBias: Tuple9<V4> = (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)
    var markLamps: Tuple4<V4> = (.zero, .zero, .zero, .zero)
    var markLampColor: Tuple4<V4> = (.zero, .zero, .zero, .zero)
    var landNear = V4(0, 0, 2048, 1.0 / 2048)
    var landFar = V4(0, 0, 24000, 1.0 / 24000)
    var wakeBoat = V4(0, 0, 0, 1)
    var wakeDrive = V4.zero
    var spare: Tuple4<V4> = (.zero, .zero, .zero, .zero)

    static let length = MemoryLayout<FrameData>.stride

    func write(to buffer: MTLBuffer) {
        var copy = self
        memcpy(buffer.contents(), &copy, FrameData.length)
    }
}

/// Set element `i` of one of `FrameData`'s fixed arrays (a homogeneous tuple).
@inline(__always) func setElement<Tuple, T>(_ tuple: inout Tuple, _ i: Int, _ value: T) {
    withUnsafeMutableBytes(of: &tuple) { $0.baseAddress!.assumingMemoryBound(to: T.self)[i] = value }
}

// MARK: - Lights (three's, as the standard shader sums them)

struct DirLight {
    /// Toward the light.
    var dir = V3(0, 1, 0)
    /// Colour x intensity.
    var color = V3.zero
    /// -1 none; 0 the sun's map; 1 + n the house's slice n.
    var shadowSlot = -1
}

struct SpotLight {
    var position = V3.zero
    /// From the lamp toward its target.
    var direction = V3(0, -1, 0)
    /// Colour x candela.
    var color = V3.zero
    var distance: Float = 0
    var decay: Float = 2
    var angle: Float = .pi / 3
    var penumbra: Float = 0
    /// The house shadow slice it reads, or -1.
    var shadowSlice = -1
}

struct PointLight {
    var position = V3.zero
    var color = V3.zero
    var distance: Float = 0
    var decay: Float = 2
}

/// One of the house lights' shadow maps: a slice of the array, drawn through `matrix`.
struct HouseShadow {
    /// World to the light's clip space (Metal's 0...1 depth).
    var matrix = matrix_identity_float4x4
    /// three's `shadow.normalBias` (metres) and `-shadow.bias`.
    var normalBias: Float = 0.02
    var bias: Float = 0.0004
}

/// The wheelhouse's own lights, as the pilot house hands them to the renderer each frame (in world,
/// that is render, coordinates).
struct HouseLights {
    /// The hemisphere fill: colour x intensity on an upward face and on a downward one.
    var fillSky = V3.zero
    var fillGround = V3.zero
    /// The sky through the windows: up to two directional lights; `shadowSlot` is 1 + their slice.
    var window: [DirLight] = []
    /// The dome lamps and the chart light: up to six.
    var spots: [SpotLight] = []
    /// The glow of the screens: up to four (shared with anything else that wants one).
    var points: [PointLight] = []
    /// The shadow maps, by slice of the array (up to eight): the matrix each is drawn and read through.
    var shadows: [HouseShadow] = []
    /// The slices to redraw this frame (the house refreshes one map a frame, in turn).
    var refresh: [Int] = []
}

// MARK: - Draw context

/// What every part of the scene needs to draw itself into a pass.
struct DrawContext {
    let encoder: MTLRenderCommandEncoder
    /// The pass's shared uniforms (`Frame` in the shaders). In a shadow pass its `viewProj` is the
    /// light's matrix, so the same vertex functions serve both.
    let frame: MTLBuffer
    /// The same, on the CPU, for culling and for parts that need the camera.
    let data: FrameData
    /// Multisample count of the pass (pipelines must match it).
    let samples: Int
    /// Which of the frames in flight this is, for per-frame buffers.
    let slot: Int
    let pass: Pass
    /// The tables of the air, and the shadow maps drawn earlier in the frame (blank in the shadow passes).
    var skyLut: MTLTexture
    var transLut: MTLTexture
    var sunShadow: MTLTexture
    var houseShadows: MTLTexture
    /// The land's mirror image for the sea (blank until drawn).
    var reflection: MTLTexture
    /// The land's baked height fields (terrain.js: nearTarget, farTarget) and her foam trail.
    var landNear: MTLTexture
    var landFar: MTLTexture
    var wakeTrail: MTLTexture
    /// The room's cube map for the chrome; nil while one of its faces is being drawn.
    var chromeEnv: MTLTexture?
    /// The frustum of the pass, for culling by bounding sphere.
    let frustum: Frustum
    /// The pass's camera is a mirror image (the faces of the cube map, which are left-handed), so
    /// front faces wind the other way.
    var mirrored = false
    var frontFacing: MTLWinding { mirrored ? .clockwise : .counterClockwise }

    var isShadow: Bool { pass == .shadow }
    var cameraPosition: V3 { data.camera.xyz }

    /// Is something on these layers drawn by this pass's camera?
    func shows(_ layers: Layers) -> Bool { !layers.isDisjoint(with: pass.cameraLayers) }

    /// Bind the frame, the shared textures and the samplers for a custom pipeline (see ShadersCore).
    func bindCommon() {
        let gpu = GPU.shared, e = encoder
        e.setVertexBuffer(frame, offset: 0, index: 1)
        e.setFragmentBuffer(frame, offset: 0, index: 0)
        e.setFragmentTexture(skyLut, index: 8)
        e.setFragmentTexture(transLut, index: 9)
        e.setFragmentTexture(sunShadow, index: 10)
        e.setFragmentTexture(houseShadows, index: 11)
        e.setFragmentTexture(reflection, index: 12)
        e.setFragmentTexture(landNear, index: 13)
        e.setFragmentTexture(landFar, index: 14)
        e.setFragmentTexture(wakeTrail, index: 15)
        e.setVertexTexture(landNear, index: 13)
        e.setVertexTexture(landFar, index: 14)
        e.setFragmentSamplerState(gpu.repeatSampler, index: 0)
        e.setFragmentSamplerState(gpu.clampSampler, index: 1)
        e.setFragmentSamplerState(gpu.shadowSampler, index: 2)
        e.setFragmentSamplerState(gpu.lutSampler, index: 3)
        e.setVertexSamplerState(gpu.repeatSampler, index: 0)
        e.setVertexSamplerState(gpu.clampSampler, index: 1)
    }

    /// Set a pipeline for this pass: in a colour pass `vertex` + `fragment`; in a shadow pass the
    /// depth-only version of `shadowVertex ?? vertex` with `shadowFragment` (nil: nothing discarded).
    func use(_ vertex: String, _ fragment: String, shadowVertex: String? = nil, shadowFragment: String? = nil,
             blend: GPU.Blend = .opaque, alphaToCoverage: Bool = false, depthWrite: Bool? = nil, depthTest: Bool = true) {
        let gpu = GPU.shared, e = encoder
        if isShadow {
            e.setRenderPipelineState(gpu.shadowPipeline(shadowVertex ?? vertex, fragment: shadowFragment))
            e.setDepthStencilState(gpu.depthWrite)
        } else {
            e.setRenderPipelineState(gpu.pipeline(vertex, fragment, blend: blend, samples: samples, alphaToCoverage: alphaToCoverage))
            let write = depthWrite ?? (blend == .opaque)
            e.setDepthStencilState(!depthTest ? gpu.depthNone : (write ? gpu.depthWrite : gpu.depthTest))
        }
        bindCommon()
    }
}

/// Six planes of a clip matrix (Metal's 0...1 depth), pointing inward.
struct Frustum {
    var planes: [V4] = []

    init(_ m: simd_float4x4) {
        let t = m.transpose
        let r0 = t.columns.0, r1 = t.columns.1, r2 = t.columns.2, r3 = t.columns.3
        planes = [r3 + r0, r3 - r0, r3 + r1, r3 - r1, r2, r3 - r2].map { p in
            let l = V3(p.x, p.y, p.z).length
            return l > 0 ? p / l : p
        }
    }

    func intersects(center c: V3, radius r: Float) -> Bool {
        for p in planes where p.x * c.x + p.y * c.y + p.z * c.z + p.w < -r { return false }
        return true
    }
}

// MARK: - Materials

/// A three.js material: MeshStandardMaterial by default, MeshBasicMaterial with `unlit`, or the
/// wheelhouse's polished stainless with `chrome` (panel.js: chromeMaterial). A class, as three's
/// are: parts share one, and a scan arriving in it shows on all of them.
final class Material {
    enum Side { case front, back, double }

    var name = ""
    /// materials.js: the manifest tag this was made for ("mat:cherry"), if any.
    var tag: String?
    /// Linear albedo; with a map, the tint multiplied into it (components may pass one).
    var color = V3(1, 1, 1)
    var opacity: Float = 1
    var transparent = false
    /// Discard below this alpha (three's `alphaTest`); 0 = off.
    var alphaTest: Float = 0
    var roughness: Float = 1
    var metalness: Float = 0
    /// Linear emissive colour, times `emissiveIntensity`.
    var emissive = V3.zero
    var emissiveIntensity: Float = 1
    var map: MTLTexture?
    var normalMap: MTLTexture?
    /// Ambient occlusion in red, roughness in green, metalness in blue.
    var ormMap: MTLTexture?
    var emissiveMap: MTLTexture?
    /// The maps' `repeat` and `offset` (UVs are in metres, so the repeat is one over the tile size).
    var uvRepeat = V2(1, 1)
    var uvOffset = V2(0, 0)
    var normalScale: Float = 1
    var aoIntensity: Float = 1
    /// materials.js: desaturateMap's amount.
    var desaturate: Float = 0
    var side = Side.front
    /// three's `shadowSide`: which faces go into a shadow map. nil = three's default (the back faces
    /// of a front-sided material, both of a double-sided one).
    var shadowSide: Side?
    var depthWrite = true
    var depthTest = true
    /// MeshBasicMaterial: the colour as is.
    var unlit = false
    /// Through the air like everything else (materials.js: patchStandardFog).
    var fog = true
    /// three's flipY: true for loaded images and canvases, false for a glTF's own textures.
    var flipY = true
    /// Sample the maps clamped rather than repeating.
    var clampMaps = false
    var blend = GPU.Blend.opaque
    /// Polished stainless: reflects the room's cube map (`color` is then its tint).
    var chrome = false

    init(color: V3 = V3(1, 1, 1), roughness: Float = 1, metalness: Float = 0) {
        self.color = color
        self.roughness = roughness
        self.metalness = metalness
    }

    /// From an sRGB hex colour, as `new THREE.MeshStandardMaterial({ color: 0x..., ... })`.
    convenience init(hex: Int, roughness: Float = 1, metalness: Float = 0) {
        self.init(color: hexLinear(hex), roughness: roughness, metalness: metalness)
    }

    /// Set the emissive colour from an sRGB hex and an intensity.
    func setEmissive(hex: Int, intensity: Float = 1) {
        emissive = hexLinear(hex)
        emissiveIntensity = intensity
    }

    var isTransparent: Bool { transparent || blend != .opaque }

    // Two things the web version's code asks of its standard materials and its picture does not have,
    // so they are off here too (the picture is what was tuned by eye, and what this port is checked
    // against). `--web-intent` turns both on, to see what the code meant.
    //
    // Aerial perspective: materials.js patches three's fog chunks to call the atmosphere, but three
    // only compiles those chunks in when `scene.fog` is set, and scene.js never sets it.
    // Desaturation: materials.js chains `desaturateMap` onto `onBeforeCompile`, but three caches
    // programs by that function's source text, every `chain()` wrapper has the same text, and the
    // program the materials end up sharing is one without it: the deck is the scan times its tint.
    static let webAerial = CommandLine.arguments.contains("--web-intent")
    static let webDesaturate = CommandLine.arguments.contains("--web-intent")

    fileprivate func params(model: simd_float4x4, receiveShadow: Bool, chromeOn: Bool) -> StdParams {
        var flags = 0
        if map != nil { flags |= 1 }
        if normalMap != nil { flags |= 2 }
        if ormMap != nil { flags |= 4 }
        if emissiveMap != nil { flags |= 8 }
        if receiveShadow { flags |= 16 }
        if side == .double { flags |= 32 }
        if unlit { flags |= 64 }
        if !fog || !Material.webAerial { flags |= 128 }
        if !flipY { flags |= 256 }
        if clampMaps { flags |= 512 }
        let e = emissive * emissiveIntensity
        return StdParams(model: model, color: V4(color, chrome ? (chromeOn ? 1 : 0) : opacity), emissive: V4(e, alphaTest),
                         material: V4(roughness, metalness, Float(flags), Material.webDesaturate ? desaturate : 0),
                         uv: V4(uvRepeat.x, uvRepeat.y, uvOffset.x, uvOffset.y),
                         extra: V4(normalScale, aoIntensity, 0, 1))
    }
}

/// Per-draw parameters of a standard part (`StdParams` in the shaders).
struct StdParams {
    var model: simd_float4x4
    var color: V4
    var emissive: V4
    var material: V4
    var uv: V4
    var extra: V4
}

/// An sRGB hex colour (0xrrggbb) in linear light, as `new THREE.Color(hex)` holds it.
func hexLinear(_ hex: Int) -> V3 {
    V3(Float(srgbToLinear(Double((hex >> 16) & 255) / 255)), Float(srgbToLinear(Double((hex >> 8) & 255) / 255)),
       Float(srgbToLinear(Double(hex & 255) / 255)))
}

/// An sRGB triple in linear light (util.js: srgb / srgbVec).
func srgbLinear(_ r: Double, _ g: Double, _ b: Double) -> V3 {
    V3(Float(srgbToLinear(r)), Float(srgbToLinear(g)), Float(srgbToLinear(b)))
}

// MARK: - Meshes

/// A geometry: on the GPU to draw, and on the CPU for picking and culling.
final class Mesh {
    let gpu: GPUMesh
    let positions: [V3]
    let indices: [UInt32]
    let boundsMin: V3
    let boundsMax: V3
    /// The bounding sphere, as three's `computeBoundingSphere` (the box's centre, the farthest vertex).
    let center: V3
    let radius: Float

    init(_ data: MeshData) {
        gpu = data.upload()
        positions = data.positions
        indices = data.indices
        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        for p in data.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        if data.positions.isEmpty { lo = .zero; hi = .zero }
        boundsMin = lo
        boundsMax = hi
        let c = (lo + hi) / 2
        center = c
        radius = data.positions.reduce(0) { max($0, simd_distance($1, c)) }
    }

    /// The nearest hit of a ray (in the mesh's own frame) on its triangles, as a distance along `dir`.
    func raycast(origin o: V3, direction d: V3) -> Float? {
        // The sphere first.
        let oc = o - center
        let b = oc.dot(d), c = oc.lengthSquared - radius * radius
        if c > 0 && (b > 0 || b * b - c * d.lengthSquared < 0) { return nil }
        var best: Float?
        for t in stride(from: 0, to: indices.count, by: 3) {
            let p0 = positions[Int(indices[t])], p1 = positions[Int(indices[t + 1])], p2 = positions[Int(indices[t + 2])]
            let e1 = p1 - p0, e2 = p2 - p0
            let h = d.cross(e2)
            let det = e1.dot(h)
            if abs(det) < 1e-12 { continue }
            let f = 1 / det
            let s = o - p0
            let u = f * s.dot(h)
            if u < 0 || u > 1 { continue }
            let qv = s.cross(e1)
            let v = f * d.dot(qv)
            if v < 0 || u + v > 1 { continue }
            let dist = f * e2.dot(qv)
            if dist > 1e-5, dist < (best ?? .infinity) { best = dist }
        }
        return best
    }
}

extension MeshData {
    /// A node-ready mesh.
    func mesh() -> Mesh { Mesh(self) }
}

// MARK: - Nodes

/// A minimal three.js `Object3D`: a transform (position, rotation, scale) relative to its parent,
/// children, and - when it has a `mesh` and a `material` - a `THREE.Mesh`. The house, the deck and
/// the props are trees of these, so they port line for line from the web version.
final class Node {
    var name = ""
    var position = V3.zero
    var quaternion = simd_quatf.identity
    var scale = V3(1, 1, 1)
    var visible = true
    private(set) var children: [Node] = []
    private(set) weak var parent: Node?

    var mesh: Mesh?
    var material: Material?
    /// What this node draws in place of a standard mesh (the glazing, an instanced thing), called
    /// with its world matrix in every colour pass its layers are in (and in the shadow passes if
    /// `castShadow`).
    var customDraw: ((DrawContext, simd_float4x4) -> Void)?
    var layers: Layers = [.default]
    var castShadow = false
    var receiveShadow = false
    var renderOrder: Float = 0
    /// three's `matrixAutoUpdate = false`: when set, this is the local matrix and position,
    /// quaternion and scale are ignored (the house and the deck hang off the boat this way).
    var matrix: simd_float4x4?
    /// three's `userData`.
    var userData: [String: Any] = [:]

    init(_ name: String = "") { self.name = name }

    /// A `THREE.Mesh`.
    convenience init(_ mesh: Mesh, _ material: Material, name: String = "") {
        self.init(name)
        self.mesh = mesh
        self.material = material
    }

    convenience init(_ data: MeshData, _ material: Material, name: String = "") {
        self.init(Mesh(data), material, name: name)
    }

    /// Euler rotation (three.js's `rotation.set(x, y, z)`, XYZ order). Reading it back is not supported.
    func setRotation(_ x: Float, _ y: Float, _ z: Float, order: String = "XYZ") {
        quaternion = simd_quatf(euler: V3(x, y, z), order: order)
    }

    var rotationX: Float { get { 0 } set { quaternion = simd_quatf(angle: newValue, axis: V3(1, 0, 0)) } }
    var rotationY: Float { get { 0 } set { quaternion = simd_quatf(angle: newValue, axis: V3(0, 1, 0)) } }
    var rotationZ: Float { get { 0 } set { quaternion = simd_quatf(angle: newValue, axis: V3(0, 0, 1)) } }

    @discardableResult func add(_ n: Node) -> Node {
        n.parent?.remove(n)
        n.parent = self
        children.append(n)
        return n
    }

    func remove(_ n: Node) {
        children.removeAll { $0 === n }
        n.parent = nil
    }

    func removeFromParent() { parent?.remove(self) }

    var localMatrix: simd_float4x4 { matrix ?? compose(position, quaternion, scale) }

    /// This node's transform in the world, through all its parents.
    var worldMatrix: simd_float4x4 {
        var m = localMatrix
        var p = parent
        while let n = p {
            m = n.localMatrix * m
            p = n.parent
        }
        return m
    }

    /// A point in this node's frame, in the world (`localToWorld`).
    func localToWorld(_ p: V3) -> V3 { worldMatrix.point(p) }
    func worldPosition() -> V3 { localToWorld(.zero) }

    /// Visit this node and everything under it (three's `traverse`: hidden ones too).
    func traverse(_ body: (Node) -> Void) {
        body(self)
        for c in children { c.traverse(body) }
    }

    /// Visit every visible node with its world matrix, parents first.
    func traverseVisible(_ parentMatrix: simd_float4x4 = matrix_identity_float4x4, _ body: (Node, simd_float4x4) -> Void) {
        guard visible else { return }
        let m = parentMatrix * localMatrix
        body(self, m)
        for c in children { c.traverseVisible(m, body) }
    }

    /// Put this node and everything under it on these layers (`o.layers.set` + `enable`).
    func setLayers(_ l: Layers) { traverse { $0.layers = l } }

    /// The nearest hit of a world-space ray on any mesh under this node (`Raycaster.intersectObject(o, true)`).
    func raycast(origin: V3, direction: V3) -> Float? {
        var best: Float?
        traverseVisible(parent?.worldMatrix ?? matrix_identity_float4x4) { n, world in
            guard let mesh = n.mesh else { return }
            let inv = world.inverse
            let o = inv.point(origin), d = inv.direction(direction)
            // The local direction is not unit if the node is scaled; the hit parameter is still the
            // world distance, because the ray's parameterisation is carried through the transform.
            if let t = mesh.raycast(origin: o, direction: d), t < (best ?? .infinity) { best = t }
        }
        return best
    }

    /// The bounding box of every mesh under this node, in this node's parent's frame times `m`.
    func bounds(_ m: simd_float4x4 = matrix_identity_float4x4) -> (min: V3, max: V3)? {
        var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
        var any = false
        traverseVisible(m) { n, world in
            guard let mesh = n.mesh else { return }
            for p in mesh.positions {
                let w = world.point(p)
                lo = simd_min(lo, w); hi = simd_max(hi, w)
                any = true
            }
        }
        return any ? (lo, hi) : nil
    }
}

// MARK: - The render list

/// Everything visible under some roots, flattened once a frame and drawn into each pass: what
/// three's renderer does with a scene. Opaque parts first (grouped by material), then the
/// transparent ones by `renderOrder`.
final class RenderList {
    struct Item {
        let node: Node
        let world: simd_float4x4
        let center: V3
        let radius: Float
    }

    private(set) var opaque: [Item] = []
    private(set) var transparent: [Item] = []

    func rebuild(_ roots: [Node]) {
        opaque.removeAll(keepingCapacity: true)
        transparent.removeAll(keepingCapacity: true)
        for root in roots {
            root.traverseVisible { n, world in
                var center = V3.zero, radius = Float.infinity
                if let mesh = n.mesh, n.material != nil {
                    center = world.point(mesh.center)
                    let u = world.upper3
                    radius = mesh.radius * max(u.columns.0.length, max(u.columns.1.length, u.columns.2.length))
                } else if n.customDraw == nil {
                    return
                }
                let item = Item(node: n, world: world, center: center, radius: radius)
                if n.customDraw != nil || (n.material?.isTransparent ?? false) { transparent.append(item) } else { opaque.append(item) }
            }
        }
        opaque.sort {
            if $0.node.renderOrder != $1.node.renderOrder { return $0.node.renderOrder < $1.node.renderOrder }
            return ObjectIdentifier($0.node.material!).hashValue < ObjectIdentifier($1.node.material!).hashValue
        }
        // A stable sort: equal render orders keep the order they were added in.
        transparent = transparent.enumerated().sorted {
            $0.element.node.renderOrder != $1.element.node.renderOrder ? $0.element.node.renderOrder < $1.element.node.renderOrder : $0.offset < $1.offset
        }.map(\.element)
    }

    /// Draw the opaque parts this pass's camera sees (in a shadow pass: the ones that cast).
    func drawOpaque(_ ctx: DrawContext) { draw(opaque, ctx) }

    /// Draw the transparent parts (not in the shadow passes: three's transparent things cast nothing here).
    func drawTransparent(_ ctx: DrawContext) {
        guard !ctx.isShadow else { return }
        draw(transparent, ctx)
    }

    private func draw(_ items: [Item], _ ctx: DrawContext) {
        let e = ctx.encoder, gpu = GPU.shared
        var bound: Material?
        var boundKind = -1
        e.setFrontFacing(ctx.frontFacing)
        for item in items {
            let n = item.node
            guard ctx.shows(n.layers) else { continue }
            if ctx.isShadow && !n.castShadow { continue }
            if item.radius.isFinite && !ctx.frustum.intersects(center: item.center, radius: item.radius) { continue }
            if let custom = n.customDraw {
                custom(ctx, item.world)
                bound = nil
                boundKind = -1
                e.setFrontFacing(ctx.frontFacing)
                continue
            }
            guard let mesh = n.mesh, let m = n.material else { continue }
            // Which faces: three's `side`, and in a shadow pass its `shadowSide`.
            let side: Material.Side = ctx.isShadow ? (m.shadowSide ?? (m.side == .front ? .back : (m.side == .back ? .front : .double))) : m.side
            e.setCullMode(side == .double ? .none : (side == .front ? .back : .front))
            if ctx.isShadow {
                if boundKind != 0 {
                    ctx.use("stdShadowVertex", "")
                    boundKind = 0
                }
            } else if m.chrome {
                if boundKind != 1 {
                    ctx.use("stdVertex", "chromeFragment")
                    boundKind = 1
                }
                e.setFragmentTexture(ctx.chromeEnv ?? gpu.blankCube, index: 0)
            } else {
                // A `transparent` standard material blends by its alpha (three's NormalBlending).
                let blend: GPU.Blend = m.blend == .opaque && m.transparent ? .alpha : m.blend
                let kind = 2 + (blend == .opaque ? 0 : (blend == .alpha ? 1 : 2)) + (m.depthWrite ? 0 : 4) + (m.depthTest ? 0 : 8)
                if boundKind != kind {
                    ctx.use("stdVertex", "stdFragment", blend: blend, depthWrite: m.depthWrite, depthTest: m.depthTest)
                    boundKind = kind
                    bound = nil
                }
                if bound !== m {
                    e.setFragmentTexture(m.map ?? gpu.blank, index: 0)
                    e.setFragmentTexture(m.normalMap ?? gpu.blank, index: 1)
                    e.setFragmentTexture(m.ormMap ?? gpu.blank, index: 2)
                    e.setFragmentTexture(m.emissiveMap ?? gpu.blank, index: 3)
                    bound = m
                }
            }
            var p = m.params(model: item.world, receiveShadow: n.receiveShadow, chromeOn: ctx.chromeEnv != nil)
            e.setVertexBytes(&p, length: MemoryLayout<StdParams>.stride, index: 2)
            if !ctx.isShadow { e.setFragmentBytes(&p, length: MemoryLayout<StdParams>.stride, index: 1) }
            e.setVertexBuffer(mesh.gpu.vertices, offset: 0, index: 0)
            e.drawIndexedPrimitives(type: .triangle, indexCount: mesh.gpu.count, indexType: .uint32, indexBuffer: mesh.gpu.indices,
                                    indexBufferOffset: 0)
        }
        e.setCullMode(.none)
    }
}
