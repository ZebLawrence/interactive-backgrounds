import Foundation
import Metal
import simd

// Materials (materials.js + the texture half of assets.js): the scanned maps wrapped in standard
// materials, with plain stand-ins where a scan is missing.
//
// One rule holds the whole thing together: **every UV in this scene is in metres**. A surface two
// metres wide has a u that runs from 0 to 2. The maps' `repeat` is then one over the tile size
// the manifest records, and nothing anywhere has to carry a UV scale. It also makes the texel
// density checkable by hand: a 1024 px map on a 1 m tile is 1024 px per metre, which is the
// project's rule for anything within arm's reach of the viewer.
//
// The scanned sets are packed as colour, normal and ORM (ambient occlusion in red, roughness in
// green, metalness in blue), so one texture serves all three.
//
// The web version starts on the stand-ins and swaps the scans in as they download. Here the files
// are in the app bundle, so a tag's maps are simply read the first time it is asked for.

/// What a tag looks like without its scan: a plain colour and a sensible finish.
let STAND_IN: [String: (color: Int, roughness: Float, metalness: Float)] = [
    "mat:teak": (0x6b4426, 0.45, 0),
    "mat:plywood": (0xb08c5e, 0.72, 0),
    "mat:paint": (0xcfd2cf, 0.46, 0.05),
    "mat:enamel": (0xe8e9e4, 0.38, 0.04),
    "mat:paint-worn": (0x9aa09c, 0.68, 0.1),
    "mat:rubber": (0x2b2f31, 0.88, 0),
    "mat:leather": (0x4a2f20, 0.62, 0),
    "mat:deck": (0x8a7352, 0.74, 0),
    "mat:steel": (0x9aa0a6, 0.42, 0.85),
    "mat:steel-brushed": (0xaab0b6, 0.3, 0.9),
    "mat:steel-rust": (0x6b4a36, 0.8, 0.4),
    "mat:rock": (0x4a4c4a, 0.88, 0),
    "mat:rock-cliff": (0x575550, 0.9, 0),
    "mat:scree": (0x6a5f50, 0.92, 0),
    "mat:heath": (0x3a4030, 0.94, 0),
    "mat:shore": (0x5c5a52, 0.9, 0),
    "mat:snow": (0xdfe6ef, 0.6, 0),
]

/// The options `Materials.get(tag, opts)` takes, applied on top of the stand-in.
struct MaterialOptions: Hashable {
    /// The colour (linear) in place of the stand-in's; with a scan it stays as the tint.
    var color: V3?
    /// A tint multiplied into the scan (linear; may exceed one, as the cherry's does).
    var tint: V3?
    var roughness: Float?
    var metalness: Float?
    var side = Material.Side.front
    var shadowSide: Material.Side?
    var transparent = false
    var opacity: Float = 1
    var emissive: V3?
    var emissiveIntensity: Float = 1
    /// Takes the colour out of the scan before the tint goes on (materials.js: desaturateMap).
    var desaturate: Float = 0
    var normalScale: Float = 1
    var aoIntensity: Float = 1
    /// Anything else that should make this a material of its own.
    var key = ""
}

/// The manifest's entry for a scanned material and for a model.
struct ManifestMaterial {
    var tile: Float
    var maps: [String: String]
}

struct ManifestModel {
    var file: String
    var scale: Float
}

/// Holds the material for every tag and hands them out. Materials are shared: ask for the same tag
/// with the same options twice and you get the same object.
final class Materials {
    static let shared = Materials()

    private(set) var materials: [String: ManifestMaterial] = [:]
    private(set) var models: [String: ManifestModel] = [:]
    /// The manifest paths that could not be read.
    private(set) var failures: [String] = []

    private struct Key: Hashable { var tag: String; var opts: MaterialOptions }
    private var byTag: [Key: Material] = [:]
    private var textures: [String: MTLTexture] = [:]
    private var missing: Set<String> = []

    private init() {
        guard let url = Assets.url("manifest.json"), let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            NSLog("Trawler: could not load the asset manifest")
            failures.append("assets/manifest.json")
            return
        }
        for (tag, value) in json["materials"] as? [String: Any] ?? [:] {
            guard let m = value as? [String: Any] else { continue }
            materials[tag] = ManifestMaterial(tile: Float((m["tile"] as? NSNumber)?.doubleValue ?? 1), maps: m["maps"] as? [String: String] ?? [:])
        }
        for (name, value) in json["models"] as? [String: Any] ?? [:] {
            guard let m = value as? [String: Any], let file = m["file"] as? String else { continue }
            models[name] = ManifestModel(file: file, scale: Float((m["scale"] as? NSNumber)?.doubleValue ?? 1))
        }
    }

    func tileOf(_ tag: String) -> Float { materials[tag]?.tile ?? 1 }

    /// One of a tag's maps ("color", "normal", "orm"), or nil if there is no such file.
    func texture(_ tag: String, _ map: String) -> MTLTexture? {
        let key = "\(tag).\(map)"
        if let t = textures[key] { return t }
        if missing.contains(key) { return nil }
        guard let path = materials[tag]?.maps[map] else { missing.insert(key); return nil }
        guard let url = Assets.url(path), let t = GPU.shared.load(url, srgb: map == "color") else {
            NSLog("Trawler: could not load \(path)")
            failures.append(path)
            missing.insert(key)
            return nil
        }
        t.label = key
        textures[key] = t
        return t
    }

    /// Decode every scan now, several at a time, so the first frame is not a string of stalls.
    func preload(_ tags: [String]? = nil) {
        var jobs: [(key: String, url: URL, srgb: Bool)] = []
        for (tag, m) in materials where tags?.contains(tag) ?? true {
            for (map, path) in m.maps where textures["\(tag).\(map)"] == nil {
                if let url = Assets.url(path) { jobs.append(("\(tag).\(map)", url, map == "color")) }
            }
        }
        var decoded = [(bytes: [UInt8], width: Int, height: Int)?](repeating: nil, count: jobs.count)
        decoded.withUnsafeMutableBufferPointer { out in
            let p = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                (p + i).initialize(to: GPU.decode(jobs[i].url))
            }
        }
        for (i, job) in jobs.enumerated() {
            guard let image = decoded[i] else { continue }
            let t = GPU.shared.data(image.bytes, width: image.width, height: image.height, channels: 4, srgb: job.srgb, mipmaps: true)
            t.label = job.key
            textures[job.key] = t
        }
    }

    /// The material for a tag (materials.js: Materials.get).
    func get(_ tag: String, _ opts: MaterialOptions = MaterialOptions()) -> Material {
        let key = Key(tag: tag, opts: opts)
        if let m = byTag[key] { return m }
        let stand = STAND_IN[tag] ?? (0x8a8a8a, 0.7, 0)
        let m = Material(color: opts.color ?? hexLinear(stand.color), roughness: opts.roughness ?? stand.roughness,
                         metalness: opts.metalness ?? stand.metalness)
        m.name = tag
        m.tag = tag
        m.side = opts.side
        m.shadowSide = opts.shadowSide
        m.transparent = opts.transparent
        m.opacity = opts.opacity
        m.emissive = opts.emissive ?? .zero
        m.emissiveIntensity = opts.emissiveIntensity
        m.desaturate = opts.desaturate
        byTag[key] = m

        // applyMaps.
        let color = texture(tag, "color"), normal = texture(tag, "normal"), orm = texture(tag, "orm")
        let tile = tileOf(tag)
        // UVs are in metres, so one repeat covers `tile` metres of surface.
        m.uvRepeat = V2(1 / tile, 1 / tile)
        if let color { m.map = color }
        if let normal {
            m.normalMap = normal
            m.normalScale = opts.normalScale
        }
        if let orm {
            // Red is ambient occlusion, green roughness, blue metalness: one texture, three slots.
            m.ormMap = orm
            m.aoIntensity = opts.aoIntensity
            // The map multiplies these, so they have to be the full value unless one was asked for.
            m.roughness = opts.roughness ?? 1
            m.metalness = opts.metalness ?? 1
        }
        // A tint stays a tint: the map is multiplied by it, so a white tint shows the scan as it is.
        if let tint = opts.tint { m.color = tint } else if color != nil && opts.color == nil { m.color = V3(1, 1, 1) }
        return m
    }
}

/// A plain painted material with no scan behind it: the window frames' enamel, a dial face, the
/// inside of a locker (materials.js: paint).
func paint(_ hex: Int, _ roughness: Float = 0.45, _ metalness: Float = 0.05, side: Material.Side = .front, transparent: Bool = false,
           opacity: Float = 1, emissive: Int = 0x000000, emissiveIntensity: Float = 1) -> Material {
    let m = Material(hex: hex, roughness: roughness, metalness: metalness)
    m.side = side
    m.transparent = transparent
    m.opacity = opacity
    m.setEmissive(hex: emissive, intensity: emissiveIntensity)
    return m
}

/// The same from sRGB components in 0...1 (the web version's `paint([r, g, b], ...)`).
func paint(_ rgb: (Double, Double, Double), _ roughness: Float = 0.45, _ metalness: Float = 0.05, side: Material.Side = .front) -> Material {
    let m = Material(color: srgbLinear(rgb.0, rgb.1, rgb.2), roughness: roughness, metalness: metalness)
    m.side = side
    return m
}

extension MeshData {
    /// Sets a box geometry's UVs to metres. three builds a box with UVs in 0..1 per face, so each face
    /// is scaled by its own size; after this a 2 m wide face really does have u running 0 to 2.
    func metreUvsBox(_ w: Float, _ h: Float, _ d: Float) -> MeshData {
        var m = self
        // three's BoxGeometry lays the faces out +x, -x, +y, -y, +z, -z, four vertices each.
        let sizes: [(Float, Float)] = [(d, h), (d, h), (w, d), (w, d), (w, h), (w, h)]
        for f in 0..<6 {
            for i in 0..<4 {
                let k = f * 4 + i
                if k < m.uvs.count { m.uvs[k] = V2(m.uvs[k].x * sizes[f].0, m.uvs[k].y * sizes[f].1) }
            }
        }
        return m
    }

    /// The same for a plane: u and v in metres across its width and height.
    func metreUvsPlane(_ w: Float, _ h: Float) -> MeshData { scaleUvs(w, h) }

    /// Scales a geometry's existing UVs by a factor. Lathes, cylinders and tubes come out with 0..1
    /// UVs whose real size depends on the shape, so this is the escape hatch for them.
    func scaleUvs(_ su: Float, _ sv: Float? = nil) -> MeshData {
        var m = self
        let sv = sv ?? su
        m.uvs = uvs.map { V2($0.x * su, $0.y * sv) }
        return m
    }
}

extension Geometry {
    /// A box with its UVs in metres.
    static func metreBox(_ w: Float, _ h: Float, _ d: Float) -> MeshData { box(w, h, d).metreUvsBox(w, h, d) }
}
