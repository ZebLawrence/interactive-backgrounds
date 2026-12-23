import Metal
import simd

// Diorama's scenes are built as three.js builds them: a tree of objects, each a mesh with a material, lit by
// lamps that are objects too. This file is that much of three.js: `Node` (Object3D / Mesh / InstancedMesh),
// `Material` (MeshStandardMaterial / MeshBasicMaterial), `Light` (SpotLight / PointLight / HemisphereLight)
// and `World` (Scene). `Renderer` draws them (shadow maps, the light probes, the reflection cube, the main
// pass), so the scene files port from the web version line for line.

// MARK: - Colours

/// A colour from a hex number as three.js reads one: sRGB, converted to linear light.
func rgb(_ hex: Int) -> V3 {
    V3(Float(srgbToLinear(Double((hex >> 16) & 255) / 255)), Float(srgbToLinear(Double((hex >> 8) & 255) / 255)), Float(srgbToLinear(Double(hex & 255) / 255)))
}

/// A colour from a CSS string ("#rrggbb", "#rgb", "rgb(...)", "rgba(...)"), as linear light.
func rgb(_ css: String) -> V3 { RGBA(css: css).linear }

/// three.js's `Color.setHSL`. three reads the three numbers in its working colour space, which is linear: the
/// result is used as it comes, with no sRGB curve taken off it (unlike a hex colour).
func hsl(_ h: Float, _ s: Float, _ l: Float) -> V3 {
    func hue2rgb(_ p: Float, _ q: Float, _ tt: Float) -> Float {
        var t = tt
        if t < 0 { t += 1 }
        if t > 1 { t -= 1 }
        if t < 1 / 6 { return p + (q - p) * 6 * t }
        if t < 1 / 2 { return q }
        if t < 2 / 3 { return p + (q - p) * 6 * (2 / 3 - t) }
        return p
    }
    let hh = h - floor(h), ss = clamp(s, 0, 1), ll = clamp(l, 0, 1)
    if ss == 0 { return V3(ll, ll, ll) }
    let p = ll <= 0.5 ? ll * (1 + ss) : ll + ss - ll * ss
    let q = 2 * ll - p
    return V3(hue2rgb(q, p, hh + 1 / 3), hue2rgb(q, p, hh), hue2rgb(q, p, hh - 1 / 3))
}

// MARK: - Textures

/// A texture and how it is sampled (three.js's `Texture`). Canvases and image files are both stored with the
/// picture's top row first, and sampled at (u, 1 - v), as WebGL's flipped uploads are.
final class Tex {
    var texture: MTLTexture
    /// `RepeatWrapping` (scanned materials) or clamped (painted pieces).
    var repeats: Bool

    init(_ texture: MTLTexture, repeats: Bool = false) { self.texture = texture; self.repeats = repeats }

    /// `CanvasTexture`: `srgb` for colour (`colorSpace = SRGBColorSpace`), false for data (normals, roughness).
    convenience init(_ canvas: Canvas, srgb: Bool = true, repeats: Bool = false, mipmaps: Bool = true) {
        self.init(GPU.shared.texture(canvas, srgb: srgb, mipmaps: mipmaps), repeats: repeats)
    }

    /// A canvas that is painted again while the app runs (`needsUpdate = true`): pass the same canvas.
    func update(_ canvas: Canvas, srgb: Bool = true, mipmaps: Bool = true) {
        texture = GPU.shared.texture(canvas, srgb: srgb, mipmaps: mipmaps)
    }

    private static var scans: [String: Tex?] = [:]

    /// One map of a scanned material set from the bundle's `materials` folder (`key`/`map`.jpg), tiled.
    /// Loaded once for the app. Missing: nil, and that surface stays plain.
    static func scan(_ key: String, _ map: String) -> Tex? {
        let id = "\(key)/\(map)"
        if let t = scans[id] { return t }
        var tex: Tex?
        if let url = Assets.url("materials/\(key)/\(map).jpg"), let t = GPU.shared.load(url, srgb: map == "color") {
            tex = Tex(t, repeats: true)
        } else {
            print("Diorama: could not load the \(key) \(map) map; that surface stays plain")
        }
        scans[id] = tex
        return tex
    }
}

/// Where the web version's assets are: in the app bundle's Resources, or (run from the package with
/// `swift run`) in `../html/assets` beside it. `DIORAMA_ASSETS` overrides both.
enum Assets {
    static let root: URL? = {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["DIORAMA_ASSETS"] { return URL(fileURLWithPath: env) }
        if let r = Bundle.main.resourceURL, fm.fileExists(atPath: r.appendingPathComponent("materials").path) { return r }
        // .build/release/Diorama -> the package -> ../html/assets
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("../html/assets").standardizedFileURL
            if fm.fileExists(atPath: candidate.appendingPathComponent("materials").path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        for rel in ["../html/assets", "diorama/html/assets", "html/assets"] {
            let candidate = cwd.appendingPathComponent(rel).standardizedFileURL
            if fm.fileExists(atPath: candidate.appendingPathComponent("materials").path) { return candidate }
        }
        return nil
    }()

    static func url(_ path: String) -> URL? {
        guard let u = root?.appendingPathComponent(path), FileManager.default.fileExists(atPath: u.path) else { return nil }
        return u
    }
}

// MARK: - Materials

enum Side { case front, back, double }
enum Blending { case normal, additive }

/// three.js's MeshStandardMaterial (and, with `unlit`, MeshBasicMaterial). Colours are linear: use `rgb(0x...)`.
final class Material {
    var color = V3(1, 1, 1)
    var opacity: Float = 1
    var roughness: Float = 1
    var metalness: Float = 0
    var emissive = V3.zero
    var emissiveIntensity: Float = 1
    var map: Tex?
    var normalMap: Tex?
    var normalScale = V2(1, 1)
    var roughnessMap: Tex?
    var metalnessMap: Tex?
    var emissiveMap: Tex?
    var side = Side.front
    var transparent = false
    /// nil: written unless the material is transparent.
    var depthWrite: Bool?
    var blending = Blending.normal
    var alphaTest: Float = 0
    var alphaToCoverage = false
    /// MeshBasicMaterial: the colour (times the map) as is; values above 1 glow in the bloom.
    var unlit = false
    /// The scenes' NEAR_LIGHTS patch: three.js stops the inverse-square law at 10 cm (it clamps the squared
    /// distance at 0.01), which a table-top scene cannot live with; this moves the clamp to 3 mm.
    var nearLights = false
    /// Takes its indirect light from the scene's irradiance volume and reflection cube (`GI.patch`).
    var gi = false
    /// The maps' transform (three's `texture.repeat` and `texture.offset`).
    var uvRepeat = V2(1, 1)
    var uvOffset = V2.zero
    var visible = true

    init() {}

    /// `new THREE.MeshStandardMaterial({...})`.
    init(color: V3 = V3(1, 1, 1), roughness: Float = 1, metalness: Float = 0, map: Tex? = nil, normalMap: Tex? = nil,
         roughnessMap: Tex? = nil, metalnessMap: Tex? = nil, emissive: V3 = .zero, emissiveMap: Tex? = nil,
         emissiveIntensity: Float = 1, side: Side = .front, transparent: Bool = false, opacity: Float = 1) {
        self.color = color; self.roughness = roughness; self.metalness = metalness
        self.map = map; self.normalMap = normalMap; self.roughnessMap = roughnessMap; self.metalnessMap = metalnessMap
        self.emissive = emissive; self.emissiveMap = emissiveMap; self.emissiveIntensity = emissiveIntensity
        self.side = side; self.transparent = transparent; self.opacity = opacity
    }

    /// `new THREE.MeshBasicMaterial({...})`.
    static func basic(color: V3 = V3(1, 1, 1), map: Tex? = nil, side: Side = .front, transparent: Bool = false, opacity: Float = 1,
                      blending: Blending = .normal, depthWrite: Bool? = nil) -> Material {
        let m = Material(color: color, map: map, side: side, transparent: transparent, opacity: opacity)
        m.unlit = true; m.blending = blending; m.depthWrite = depthWrite
        return m
    }

    /// Change properties in a chain: `Material(...).with { $0.nearLights = true }`.
    @discardableResult func with(_ body: (Material) -> Void) -> Material { body(self); return self }

    var writesDepth: Bool { depthWrite ?? !transparent }
}

// MARK: - Objects

/// A model matrix from a position, rotation and scale, as an Object3D composes them.
func compose(_ p: V3, _ q: simd_quatf, _ s: V3 = V3(1, 1, 1)) -> simd_float4x4 {
    simd_float4x4(translation: p) * simd_float4x4(q) * simd_float4x4(scale: s)
}

/// `quatAxis(angle, x, y, z)`.
func quatAxis(_ angle: Float, _ x: Float, _ y: Float, _ z: Float) -> simd_quatf {
    simd_quatf(angle: angle, axis: simd_normalize(V3(x, y, z)))
}

extension simd_quatf {
    static let identity = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)

    /// three.js's `Quaternion.setFromEuler` with the given order ("XYZ" by default).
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

/// The instances of an `InstancedMesh`: one matrix each.
final class Instances {
    private(set) var matrices: [simd_float4x4]
    private(set) var buffer: MTLBuffer
    /// How many are drawn (three's `mesh.count`).
    var count: Int

    init(count: Int) {
        matrices = [simd_float4x4](repeating: matrix_identity_float4x4, count: max(count, 1))
        buffer = GPU.shared.buffer(matrices)
        self.count = count
    }

    /// `setMatrixAt`; call `commit()` when done (`instanceMatrix.needsUpdate = true`).
    func set(_ i: Int, _ m: simd_float4x4) { matrices[i] = m }

    func commit() {
        matrices.withUnsafeBytes { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
    }
}

/// A three.js `Object3D`: a transform relative to its parent, children, and optionally a mesh with a material
/// (`Mesh`), instances of it (`InstancedMesh`), or a drawing of its own (a `ShaderMaterial`).
class Node {
    var position = V3.zero
    /// Euler angles (three's `rotation`); setting them, or `rotationOrder`, sets `quaternion`.
    var rotation = V3.zero { didSet { quaternion = simd_quatf(euler: rotation, order: rotationOrder) } }
    var rotationOrder = "XYZ" { didSet { quaternion = simd_quatf(euler: rotation, order: rotationOrder) } }
    var quaternion = simd_quatf.identity
    var scale = V3(1, 1, 1)
    var visible = true
    private(set) var children: [Node] = []
    private(set) weak var parent: Node?
    var name = ""

    var mesh: GPUMesh?
    var material: Material?
    var instances: Instances?
    var castShadow = false
    var receiveShadow = false
    /// The layers this object is on, as a bit mask (three's `layers`; an object is on layer 0 until told otherwise).
    var layers: UInt32 = 1
    var renderOrder = 0
    /// A drawing of its own in place of a mesh and material: called in the passes that draw its layer
    /// (never the shadow passes), with its world matrix. Transparent ones are drawn after everything opaque.
    var draw: ((DrawContext, simd_float4x4) -> Void)?
    var drawTransparent = true
    /// Anything the scene wants to hang on it (three's `userData`).
    var userData: [String: Float] = [:]

    init(_ name: String = "") { self.name = name }

    /// `new THREE.Mesh(geometry, material)`.
    init(mesh: GPUMesh, material: Material) { self.mesh = mesh; self.material = material }

    convenience init(_ geo: MeshData, _ material: Material) { self.init(mesh: geo.upload(), material: material) }

    /// `layers.set(n)`: on layer n only.
    func setLayer(_ n: Int) { layers = 1 << UInt32(n) }

    /// `rotation.set(x, y, z, order)`.
    func setRotation(_ x: Float, _ y: Float, _ z: Float, order: String = "XYZ") {
        rotationOrder = order
        rotation = V3(x, y, z)
    }

    private func attach(_ n: Node) {
        n.parent?.remove(n)
        n.parent = self
        children.append(n)
    }

    @discardableResult func add(_ n: Node) -> Node { attach(n); return n }

    func add(_ first: Node, _ second: Node, _ more: Node...) { attach(first); attach(second); more.forEach(attach) }

    func remove(_ n: Node) {
        children.removeAll { $0 === n }
        n.parent = nil
    }

    var localMatrix: simd_float4x4 { compose(position, quaternion, scale) }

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
    func localToWorld(_ p: V3) -> V3 {
        let w = worldMatrix * V4(p, 1)
        return V3(w.x, w.y, w.z)
    }

    /// A point in the world, in this node's frame (`worldToLocal`).
    func worldToLocal(_ p: V3) -> V3 {
        let w = worldMatrix.inverse * V4(p, 1)
        return V3(w.x, w.y, w.z)
    }

    func worldPosition() -> V3 { localToWorld(.zero) }

    /// Visit this node and everything under it, visible or not (three's `traverse`).
    func traverseAll(_ body: (Node) -> Void) {
        body(self)
        for c in children { c.traverseAll(body) }
    }

    /// Visit every visible node with its world matrix, parents first.
    func traverse(_ parentMatrix: simd_float4x4 = matrix_identity_float4x4, _ body: (Node, simd_float4x4) -> Void) {
        guard visible else { return }
        let m = parentMatrix * localMatrix
        body(self, m)
        for c in children { c.traverse(m, body) }
    }
}

/// `new THREE.Group()`.
typealias Group = Node

// MARK: - Lights

/// three.js's SpotLight, PointLight and HemisphereLight (intensities in its physical units: candela for the
/// first two). A lamp is an object: add it to the scene, and a spot lamp's `target` too.
final class Light: Node {
    enum Kind { case spot, point, hemisphere }
    let kind: Kind
    var color: V3
    var intensity: Float
    /// Where the light stops (0: nowhere), and how fast it falls off (2: the inverse-square law).
    var distance: Float = 0
    var decay: Float = 2
    /// A spot lamp's half angle and how much of it is soft edge.
    var angle: Float = .pi / 3
    var penumbra: Float = 0
    /// What a spot lamp points at (in the scene like any object).
    let target = Node("target")
    /// A hemisphere light's colour from below.
    var groundColor = V3.zero

    // The shadow map (three's `light.shadow`): `shadowNear`/`shadowFar` are its camera's; a lamp with a
    // `distance` is cut off there instead of at `shadowFar`, as in three.js.
    var shadowMapSize = 512
    var shadowNear: Float = 0.5
    var shadowFar: Float = 500
    var shadowBias: Float = 0
    var shadowNormalBias: Float = 0
    var shadowMap: MTLTexture?

    private init(_ kind: Kind, _ color: V3, _ intensity: Float) {
        self.kind = kind; self.color = color; self.intensity = intensity
        super.init("light")
    }

    /// `new THREE.SpotLight(color, intensity, distance, angle, penumbra, decay)`.
    static func spot(_ color: V3, _ intensity: Float, distance: Float = 0, angle: Float = .pi / 3, penumbra: Float = 0, decay: Float = 2) -> Light {
        let l = Light(.spot, color, intensity)
        l.distance = distance; l.angle = angle; l.penumbra = penumbra; l.decay = decay
        return l
    }

    /// `new THREE.PointLight(color, intensity, distance, decay)`.
    static func point(_ color: V3, _ intensity: Float, distance: Float = 0, decay: Float = 2) -> Light {
        let l = Light(.point, color, intensity)
        l.distance = distance; l.decay = decay
        return l
    }

    /// `new THREE.HemisphereLight(skyColor, groundColor, intensity)`.
    static func hemisphere(_ sky: V3, _ ground: V3, _ intensity: Float) -> Light {
        let l = Light(.hemisphere, sky, intensity)
        l.groundColor = ground
        return l
    }

    var shadowCameraFar: Float { distance > 0 ? distance : shadowFar }
}

// MARK: - The scene

/// three.js's `Scene`, with the renderer's shadow-map switches.
final class World {
    let root = Node("scene")
    /// The colour behind everything (linear).
    var background = rgb(0x05070a)
    /// `renderer.shadowMap.autoUpdate`: redraw every lamp's shadow map every frame. Off, they are drawn only
    /// when `shadowNeedsUpdate` is raised (a scene that stands still draws them once).
    var shadowAutoUpdate = true
    var shadowNeedsUpdate = true
    /// The layers whose objects cast shadows (all of them, unless a scene says otherwise).
    var shadowLayers: UInt32 = ~0

    func add(_ n: Node) { root.add(n) }
    func remove(_ n: Node) { root.remove(n) }
}

/// How a scene wants to be finished (the skins' `look`): contact shadows, bloom, exposure, the corners' fall-off.
struct Look {
    struct AO { var radius: Float; var intensity: Float }
    struct Bloom { var strength: Float; var radius: Float; var threshold: Float }
    var ao: AO?
    var bloom: Bloom?
    var exposure: Float = 1
    var vignette: Float = 0
}

// MARK: - Drawing

/// The passes a frame is drawn in.
enum Pass { case main, shadow, probe, env }

/// What a custom drawing needs to draw itself into a pass.
struct DrawContext {
    let encoder: MTLRenderCommandEncoder
    /// The pass's uniforms (`PassU` in the shaders): bound at vertex buffer 1 and fragment buffer 0.
    let frame: MTLBuffer
    let frameOffset: Int
    /// The lamps and the bounced light (`LightsU`), should a custom shader want them: fragment buffer 2.
    let lights: MTLBuffer
    /// Multisample count and colour format of the pass (pipelines must match them).
    let samples: Int
    let pass: Pass
    /// The eye (or the probe) the pass is drawn from, in the world.
    let camera: V3
    let viewProj: simd_float4x4
    let time: Float

    /// Set a pipeline for this pass and bind the pass's uniforms.
    func use(_ vertex: String, _ fragment: String, blend: GPU.Blend = .opaque, depthWrite: Bool? = nil) {
        let gpu = GPU.shared, e = encoder
        e.setRenderPipelineState(gpu.pipeline(vertex, fragment, blend: blend, samples: samples))
        e.setDepthStencilState((depthWrite ?? (blend == .opaque)) ? gpu.depthWrite : gpu.depthTest)
        e.setCullMode(.none)
        e.setVertexBuffer(frame, offset: frameOffset, index: 1)
        e.setFragmentBuffer(frame, offset: frameOffset, index: 0)
        e.setFragmentSamplerState(gpu.repeatSampler, index: 0)
        e.setFragmentSamplerState(gpu.clampSampler, index: 1)
    }
}
