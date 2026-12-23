import Foundation
import Metal
import simd

// Hangar — Phobos sky: Mars, the sun, the stars, the ground outside and the outside of the base (sky.js).
//
// PhobosSky(level:rng:edges:shell:data:) builds everything as `items` (the scene adds them to the World;
// edges and shell: phobos.openEdges / planShell, when the caller already made them); update(dt, camera)
// turns Mars (slowly: the face it shows drifts by a full turn every 11 hours, as it does from Phobos) and keeps
// the stars sized for the pixel ratio; setAsset(kind, name) takes the Mars mosaic and the regolith and
// concrete scans as they stream in (from `Assets.shared`); the sky works on stand-ins until each arrives.
//
// The real sky (phobos.skyOrientation turns it so the galactic centre hangs beside Mars, away from the sun):
// the Hipparcos stars as points, the NASA SVS Milky Way on a sphere; `data` (loadSkyData) brings the
// catalogue and the real ground's heights, and without them the sky and ground fall back to made-up ones.
//
// The sky (stars, the sun's disc, Mars) is drawn in a frame that moves with whichever camera renders it (main
// view, probe faces, the slime's mirror): positions are directions times a fixed distance, rotated by the
// camera but never translated, and pushed to the far plane, so it is infinitely far for every camera and
// everything else simply draws over it. (The web version draws all three first with no depth test. Here Mars
// still is; the stars and the sun's disc, which blend additively, are drawn like the Milky Way: after the
// opaque scene, depth-tested at the far plane. The picture is the same, and a room with no view out pays
// nothing for them.)
//
// Mars is a sphere 42.4° across (3390 km radius at 9376 km), about 25° up in the direction the windows and the
// courtyard face (phobos.marsDirection), wearing the Viking MDIM2.1 mosaic, lit by the same sun as the ground
// from 100° of azimuth to one side, so a terminator crosses it. Its relief comes from the mosaic's own
// luminance gradient (it brings out craters and canyons near the terminator) and the mosaic is sharpened
// slightly against its next mip, so at fov 15° the surface reads crisp rather than smeared.
//
// The sun: a directional light (white, 6) 30° up, with one 4096 shadow map fitted to the base and a margin
// round it, rendered only when something in it changes (the base is static; call refreshShadow() when
// something in it moves). The renderer draws the map and lights the standard materials from what this class
// exposes (sunDir, sunColor, sunShadowMatrix, the biases, shadowDirty). Boulders beyond that box get a planar
// shadow: the rock projected onto its ground plane along the sun, multiplied in. Near boulders are two shapes
// built in code for each seed (codeRock); far ones a 320-triangle lump. All wear the regolith scan, mapped
// triplanar. Terrain and boulders use an outdoor shader (sun, shadow, fill, Mars's warm light) instead of the
// standard one, which would make every outdoor pixel pay for the interior's lamps; Emergency Power never
// reaches them.
//
// Ground: phobos.makeTerrain's heightfield as a 1 m grid round the base (with a skirt) and a polar mesh out to
// 2 km whose rings widen with distance (the inner rings close onto the grid's edge), both cut into chunks that
// share one vertex buffer so every camera culls them. The grid discards
// fragments inside the base's footprint (a 5 cm mask), so the courtyard floor, the pits and the rooms are
// the level's own; the exterior sectors' floors are the terrain itself. With the real ground (phobos.js)
// its de-shaded 0.5 m photograph is the albedo and its 2 m normals light the far mesh's craters (see the
// GROUND parts of the outdoor shader); otherwise: regolith scan, with an albedo
// multiplier per vertex (crater ejecta, groove floors, dust patches) and the scan's own large-scale
// luminance re-sampled at 13x to break its repeat. The base's outside (façades, roofs, parapets) is
// phobos.planShell in the stained concrete scan.

/// The real ground's heights and the star catalogue (loadSkyData).
struct SkyData {
    var ground: GroundData?
    var stars: StarCatalogue?
}

nonisolated(unsafe) private var skyDataCache: SkyData?

/// The real ground's heights (ground.bin) and the star catalogue (stars.bin), read once for the life of the
/// app (reseeds reuse them). Never fails: a file that is missing is nil, and the sky falls back to made-up
/// ground or stars.
func loadSkyData() -> SkyData {
    if let d = skyDataCache { return d }
    func get<T>(_ name: String, _ decode: (Data) -> T?) -> T? {
        guard let url = Assets.shared.dataURL(name), let data = try? Data(contentsOf: url, options: .alwaysMapped), let v = decode(data) else {
            NSLog("Hangar: \(name) unavailable, using a stand-in")
            return nil
        }
        return v
    }
    let d = SkyData(ground: get("ground.bin") { decodeGround($0) }, stars: get("stars.bin") { let c = decodeStars($0); return c.count > 0 ? c : nil })
    skyDataCache = d
    return d
}

let SKY_DISTANCE = 100.0 // m: radius of the camera-relative sky frame (anything inside the far plane)
let SUN_SHADOW_SIZE = 4096
let SHADOW_MARGIN = 15.0 // m round the base inside the sun's shadow map
private let MARS_TURN_S = 11.1 * 3600 // s for Mars to show a full turn from Phobos
private let NEAR_STEP = 1.0 // m, the grid round the base
private let NEAR_MARGIN = 60.0 // m beyond the base on every side
private let FAR_RINGS = 120, FAR_SEGMENTS = 720
private let MASK_RES = 0.05 // m per mask pixel
private let SHADOW_TINT: Float = 0.08 // what a planar shadow leaves of the sunlit ground (ambient only, airless)
// Phobos is dark (albedo about 0.07): the moon scan, light grey, is scaled down to it on the open ground.
private let STAND_IN = V3(0.07, 0.066, 0.062)
private let REGOLITH_TINT = V3(0.2, 0.19, 0.18)
// The rocks: the regolith scan, a little lighter than the open ground, and a flat stand-in until it arrives.
private let ROCK_TINT = V3(0.32, 0.31, 0.3)
private let ROCK_STAND_IN = V3(0.32, 0.31, 0.3) * 0.35
private let ROCK_TRIPLANAR: Float = 0.6 // the scan's repeats per metre on the rocks (it covers 2 m on the ground)

private let GROUND_CONTRAST: Float = 1.8 // exponent on the real ground's albedo multiplier
private let STAR_GAIN: Float = 3.0 // linear brightness of a V 0 star's centre pixel
private let MW_GAIN: Float = 0.15 // the Milky Way map's stored value (radiance / 0.2) to linear
private let OUTDOOR_FILL = V3(0.1, 0.1, 0.11)
private let MARS_FILL = V3(0.22, 0.11, 0.05) // Mars at half phase, 42° across, albedo 0.25

/// An outdoor material (see SkyShaders.swift). `tint`, `mask`, `antiTile`, `ground` (terrain.ground),
/// `triplanar` (map repeats per metre, projected along the world axes instead of the uvs). Each item that
/// wears it binds it with its own per-vertex extras (vertex colour, relief weight) through `bind(extra:)`.
final class OutdoorMaterial {
    struct Mask { var texture: MTLTexture; var min: V2; var size: V2 }

    let material: Material
    var map: MTLTexture?
    var normalMap: MTLTexture?
    var normalScale = V2(1, 1)
    var tint: V3
    var groundAlbedo: MTLTexture?
    var groundNormal: MTLTexture?
    private let mask: Mask?
    private let ground: GroundPlacement?
    private let antiTile: Bool
    private let triplanar: Float
    private unowned let sky: PhobosSky

    init(_ sky: PhobosSky, name: String = "outdoor", tint: V3 = V3(1, 1, 1), mask: Mask? = nil, antiTile: Bool = false,
         ground: GroundPlacement? = nil, triplanar: Float = 0) {
        self.sky = sky
        self.tint = tint
        self.mask = mask
        self.antiTile = antiTile
        self.ground = ground
        self.triplanar = triplanar
        material = Material(name)
        material.vertex = "outdoorVertex"
        material.instancedVertex = "outdoorInstancedVertex"
        material.fragment = "outdoorFragment"
    }

    func setMaps(_ map: MTLTexture?, _ normalMap: MTLTexture?, _ normalScale: V2? = nil) {
        self.map = map
        self.normalMap = normalMap
        if let normalScale { self.normalScale = normalScale }
    }

    /// The item's `bind`: the per-vertex extras in vertex buffer 4, the parameters and maps for the fragment.
    func bind(extra: MTLBuffer) -> (DrawContext, Item) -> Void {
        { [unowned self] ctx, _ in
            let e = ctx.encoder, gpu = GPU.shared
            e.setVertexBuffer(extra, offset: 0, index: 4)
            if ctx.isShadow { return }
            var flags = 0
            if self.mask != nil { flags |= 1 }
            if self.ground != nil { flags |= 2 }
            if self.antiTile { flags |= 4 }
            if self.triplanar > 0 { flags |= 8 }
            var u = UniformWriter()
            u.vec(self.tint, self.triplanar)
            u.vec(self.sky.sunDir, Float(SUN_INTENSITY))
            u.vec(OUTDOOR_FILL)
            u.vec(self.sky.marsDir)
            u.vec(MARS_FILL)
            u.vec(V4(self.normalScale.x, self.normalScale.y, self.map != nil ? 1 : 0, self.normalMap != nil ? 1 : 0))
            if let m = self.mask { u.vec(V4(m.min.x, m.min.y, m.size.x, m.size.y)) } else { u.vec(V4(0, 0, 1, 1)) }
            if let g = self.ground {
                u.vec(V4(Float(g.center[0]), Float(g.center[1]), Float(g.cos), Float(g.sin)))
                u.vec(V4(Float(g.size), GROUND_CONTRAST, self.groundAlbedo != nil ? 1 : 0, self.groundNormal != nil ? 1 : 0))
            } else {
                u.vec(V4(0, 0, 1, 0))
                u.vec(V4(1, GROUND_CONTRAST, 0, 0))
            }
            u.vec(V4(Float(flags), 0, 0, 0))
            u.floats.withUnsafeBytes { e.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
            e.setFragmentTexture(self.map ?? gpu.white, index: 10)
            e.setFragmentTexture(self.normalMap ?? gpu.flatNormal, index: 11)
            e.setFragmentTexture(self.mask?.texture ?? gpu.white, index: 12)
            e.setFragmentTexture(self.groundAlbedo ?? gpu.white, index: 13)
            e.setFragmentTexture(self.groundNormal ?? gpu.flatNormal, index: 14)
            e.setFragmentSamplerState(PhobosSky.nearestSampler, index: 6)
        }
    }
}

/// Seeded 3D value noise in [-1, 1] (smoothstep-blended lattice values).
private func valueNoise3(_ rng: Rng) -> (Double, Double, Double) -> Double {
    var perm = [Int](repeating: 0, count: 512)
    var val = [Float](repeating: 0, count: 256)
    for i in 0..<256 { perm[i] = i; val[i] = Float(rng.range(-1, 1)) }
    var i = 255
    while i > 0 { let j = Int((rng.next() * Double(i + 1)).rounded(.down)); perm.swapAt(i, j); i -= 1 }
    for i in 0..<256 { perm[256 + i] = perm[i] }
    func h(_ x: Int, _ y: Int, _ z: Int) -> Double { Double(val[perm[perm[perm[x & 255] + (y & 255)] + (z & 255)]]) }
    func s(_ t: Double) -> Double { t * t * (3 - 2 * t) }
    func l(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    return { x, y, z in
        let xf = x.rounded(.down), yf = y.rounded(.down), zf = z.rounded(.down)
        let xi = Int(xf), yi = Int(yf), zi = Int(zf)
        let fx = s(x - xf), fy = s(y - yf), fz = s(z - zf)
        return l(
            l(l(h(xi, yi, zi), h(xi + 1, yi, zi), fx), l(h(xi, yi + 1, zi), h(xi + 1, yi + 1, zi), fx), fy),
            l(l(h(xi, yi, zi + 1), h(xi + 1, yi, zi + 1), fx), l(h(xi, yi + 1, zi + 1), h(xi + 1, yi + 1, zi + 1), fx), fy),
            fz)
    }
}

/// three's BufferGeometryUtils.mergeVertices on positions alone (tolerance 1e-4): an indexed mesh whose
/// triangles share their corners, so computeVertexNormals smooths across them.
private func mergedPositions(_ soup: MeshData) -> MeshData {
    struct Key: Hashable { let x: Int, y: Int, z: Int }
    var seen: [Key: UInt32] = [:]
    var m = MeshData()
    for i in soup.indices {
        let p = soup.positions[Int(i)]
        let k = Key(x: Int((p.x * 1e4).rounded()), y: Int((p.y * 1e4).rounded()), z: Int((p.z * 1e4).rounded()))
        if let j = seen[k] { m.indices.append(j); continue }
        let j = UInt32(m.positions.count)
        seen[k] = j
        m.positions.append(p)
        m.indices.append(j)
    }
    return m
}

/// A rock shape: its geometry, per-vertex colour, and its bounding box's largest side, centre and bottom.
struct RockShape {
    var geo: MeshData
    var shade: [Float]
    var extent: Float
    var centre: V3
    var minY: Float
    var radius: Float // of the bounding sphere about `centre`
}

private func rockShape(_ g: MeshData, _ shade: [Float]) -> RockShape {
    var lo = g.positions[0], hi = g.positions[0]
    for p in g.positions { lo = simd_min(lo, p); hi = simd_max(hi, p) }
    let size = hi - lo, c = (lo + hi) / 2
    var r: Float = 0
    for p in g.positions { r = max(r, simd_distance(p, c)) }
    return RockShape(geo: g, shade: shade, extent: max(size.x, size.y, size.z), centre: c, minY: lo.y, radius: r)
}

/// A boulder built in code (the near rocks; no scanned model): an icosphere squashed to a seeded ellipsoid and
/// bent by two octaves of noise, then cut by a few seeded planes for the flat broken faces of fractured rock,
/// and roughened lightly so those faces are not glassy. Vertex colour darkens the hollows (a cheap occlusion).
/// `detail` is the icosphere's segments per edge less one: 15 makes 5120 triangles, 27 makes 15680. No uvs: its
/// material maps triplanar.
func codeRock(_ rng: Rng, _ detail: Int) -> RockShape {
    var g = mergedPositions(Geometry.icosahedron(radius: 1, detail: detail))
    let noise = valueNoise3(rng)
    let e = [1, rng.range(0.55, 0.75), rng.range(0.75, 0.95)] // x is the long axis, y the flattened one
    var cuts: [(n: D3, d: Double)] = []
    let n = rng.int(8, 12)
    for i in 0..<n {
        let y = i == 0 ? rng.range(0.75, 1) : rng.range(-0.3, 0.75) // one across the top, the rest round the sides
        let a = rng.range(0, Double.pi * 2), r = (1 - y * y).squareRoot()
        let nx = cos(a) * r, nz = sin(a) * r
        // The ellipsoid's reach along the normal, so a cut takes the same share off a long side as a short one.
        let reach = hypot3(nx * e[0], y * e[1], nz * e[2])
        cuts.append((D3(nx, y, nz), rng.range(0.45, 0.8) * reach))
    }
    var col = [Float](repeating: 1, count: g.positions.count)
    for i in g.positions.indices {
        let ux = Double(g.positions[i].x), uy = Double(g.positions[i].y), uz = Double(g.positions[i].z)
        let bend = noise(ux * 1.3, uy * 1.3, uz * 1.3) * 0.22 + noise(ux * 3.1 + 7.3, uy * 3.1, uz * 3.1) * 0.08
        let x = ux * (1 + bend) * e[0], y = uy * (1 + bend) * e[1], z = uz * (1 + bend) * e[2]
        // Every point slides in along its own ray from the centre to the nearest cut it lies beyond: the surface
        // stays star-shaped, so the faces meet in clean edges and nothing folds over (pushing points along the
        // cuts' normals instead leaves fins where two cuts meet on a lumpy surface).
        var k = 1.0
        for c in cuts {
            let t = x * c.n[0] + y * c.n[1] + z * c.n[2]
            if t > c.d { k = min(k, c.d / t) }
        }
        // Relief on the broken faces (a gentle warp and pitted grain), so they are not glassy planes; along the ray too.
        let relief = noise(ux * 4.2 + 1.7, uy * 4.2, uz * 4.2) * 0.03 + noise(ux * 11 + 3.1, uy * 11, uz * 11) * 0.016
            + noise(ux * 27, uy * 27 + 5.7, uz * 27) * 0.006
        k *= 1 + relief / hypot3(x, y, z)
        g.positions[i] = V3(Float(x * k), Float(y * k), Float(z * k))
        col[i] = Float(min(1.08, max(0.6, 0.94 + bend * 0.8 + relief * 3)))
    }
    g.computeVertexNormals()
    g.uvs = [V2](repeating: .zero, count: g.positions.count)
    return rockShape(g, col)
}

/// A lumpy rock: an icosphere (320 triangles) pushed in and out by a fixed hash of each vertex, flattened.
func lowPolyRock() -> RockShape {
    var g = mergedPositions(Geometry.icosahedron(radius: 0.5, detail: 2))
    for i in g.positions.indices {
        let x = Double(g.positions[i].x), y = Double(g.positions[i].y), z = Double(g.positions[i].z)
        let h = sin(x * 12.9898 + y * 78.233 + z * 37.719) * 43758.5453
        let k = 0.82 + 0.3 * (h - h.rounded(.down)) + 0.12 * sin(x * 7 + z * 5)
        g.positions[i] = V3(Float(x * k * 1.1), Float(y * k * 0.7), Float(z * k))
    }
    // Planar uvs from above are enough for a rock this far away.
    g.uvs = g.positions.map { V2($0.x + 0.5, $0.z + 0.5) }
    g.computeVertexNormals()
    return rockShape(g, [Float](repeating: 1, count: g.positions.count))
}

private func roofGeometry(_ roofs: [ShellRoof]) -> MeshData {
    var m = MeshData()
    for r in roofs {
        for t in triangulate(r.poly) {
            let a = r.poly[t[0]]
            var b = r.poly[t[1]], c = r.poly[t[2]]
            let crossY = (b[1] - a[1]) * (c[0] - a[0]) - (b[0] - a[0]) * (c[1] - a[1])
            if crossY <= 0 { swap(&b, &c) }
            for p in [a, b, c] {
                m.indices.append(UInt32(m.positions.count))
                m.positions.append(V3(Float(p[0]), Float(r.y), Float(p[1])))
                m.uvs.append(V2(Float(p[0] / 2), Float(p[1] / 2)))
                m.normals.append(V3(0, 1, 0))
            }
        }
    }
    return m
}

final class PhobosSky {
    /// Nearest, clamped: the footprint mask.
    static let nearestSampler: MTLSamplerState = {
        let d = MTLSamplerDescriptor()
        d.minFilter = .nearest
        d.magFilter = .nearest
        d.mipFilter = .notMipmapped
        d.sAddressMode = .clampToEdge
        d.tAddressMode = .clampToEdge
        return GPU.shared.device.makeSamplerState(descriptor: d)!
    }()

    let level: Level
    /// Everything this class draws; the scene adds them to the World (and again after `itemsChanged`).
    private(set) var items: [Item] = []
    let edges: OpenEdges
    let marsDir: V3
    /// Toward the sun.
    let sunDir: V3
    /// Exterior objects take the largest courtyard's probe.
    let envSector: String
    let data: SkyData
    private(set) var terrain: Terrain!
    private(set) var shell: ShellPlan!
    /// The façades and the roofs (their geometry kept: the sun-reach rays use them).
    private(set) var shellMeshes: [Item] = []
    /// The renderer's pixel ratio (three's getPixelRatio): the stars' size follows it. Set by the scene.
    var pixelRatio: Float = 1

    // The sun, for the renderer: a DirectionalLight(white, SUN_INTENSITY) with a static shadow map.
    let sunColor = V3(1, 1, 1) * Float(SUN_INTENSITY)
    let sunOn = true
    /// World to the clip space of the sun's orthographic shadow camera (Metal's 0...1 depth).
    private(set) var sunShadowMatrix = matrix_identity_float4x4
    let sunShadowSize = SUN_SHADOW_SIZE
    let sunBias: Float = -0.0003
    let sunNormalBias: Float = 0.04
    /// The sun's shadow map wants one re-render (the renderer clears this when it has drawn it).
    var shadowDirty = true
    private(set) var shadowBox = PlanBounds(x0: 0, z0: 0, x1: 0, z1: 0)

    // Mars.
    private var mars: Item!
    private var marsMap: MTLTexture?
    private var marsTexel = V2(1 / 8192, 1 / 4096)
    private(set) var marsPole = V3(0, 1, 0)
    private(set) var marsSpin: Float = 0
    private var marsSpinD = 0.0
    private var marsFrame = matrix_identity_float4x4
    private var marsPosition = V3.zero

    private var skyMatrix = matrix_identity_float4x4
    private var stars: Item!
    private var milkyWay: Item!
    private var mwMap: MTLTexture?
    private var washMarsCos: Float = 0
    private var sunDisc: Item!

    private var nearMat: OutdoorMaterial!
    private var farMat: OutdoorMaterial!
    private(set) var nearRect = PlanBounds(x0: 0, z0: 0, x1: 0, z1: 0)
    private var maskTex: MTLTexture?
    private var shellMat: Material!
    private var boulderPlan: [Boulder] = []
    private var boulders: [Item] = []
    private var rocks: [String: RockShape] = [:]
    private var rockMeshes: [String: (mesh: GPUMesh, extra: MTLBuffer)] = [:]
    private var rockMats: [String: OutdoorMaterial] = [:]
    private var planarMat: Material?

    init(level: Level, rng: Rng, edges: OpenEdges? = nil, shell: ShellPlan? = nil, data: SkyData = SkyData()) {
        self.level = level
        let edges = edges ?? openEdges(level)
        self.edges = edges
        let mars = marsDirection(level, edges)
        marsDir = mars.dir.f
        sunDir = simd_normalize(sunDirection(mars.flat, rng.next() < 0.5 ? 1 : -1).f)
        // Exterior objects take the largest courtyard's probe.
        func area(_ p: [D2]) -> Double {
            var a = 0.0
            for i in p.indices { let q = p[(i + 1) % p.count]; a += p[i][0] * q[1] - q[0] * p[i][1] }
            return abs(a) / 2
        }
        var yard: Sector?
        var best = -1.0
        for s in level.sectors where s.has("courtyard") { let a = area(s.poly); if a > best { best = a; yard = s } }
        envSector = yard?.id ?? level.sectors[0].id
        self.data = data

        let starRng = rng.fork("stars")
        buildSky(starRng, rng.next())
        terrain = makeTerrain(level, rng.fork("terrain"), mars.flat, data.ground)
        buildSun()
        buildTerrain()
        self.shell = shell ?? planShell(level, edges)
        buildShell()
        boulderPlan = scatterBoulders(terrain, rng.fork("boulders"), shadowBox)
        // This seed's two rock shapes: 'a' for some of the big ones (finer), 'b' for the rest.
        let shapes = rng.fork("rock-shapes")
        rocks["a"] = codeRock(shapes.fork("a"), 27)
        rocks["b"] = codeRock(shapes.fork("b"), 15)
        buildBoulders()
        // Whatever has already arrived.
        for (kind, name) in [("image", "mars"), ("image", "milkyway"), ("image", "ground-albedo"), ("image", "ground-normal"),
                             ("material", "mat:regolith"), ("material", "mat:concrete-stained")] {
            setAsset(kind, name)
        }
    }

    // ---- sky ----
    private func buildSky(_ rng: Rng, _ phase: Double) {
        let D = Float(SKY_DISTANCE)
        // Mars: local +y is its pole. The pole leans 20° off the sky's vertical through Mars, and the face it
        // shows starts at a seeded longitude.
        let radius = D * Float(sin((marsAngularDiameter() / 2) * Double.pi / 180))
        let m = Material("mars")
        m.vertex = "marsVertex"
        m.fragment = "marsFragment"
        m.depthTest = false
        m.depthWrite = false
        mars = Item(Geometry.sphere(radius: radius, widthSegments: 256, heightSegments: 128), m, name: "mars")
        mars.localRadius = 0 // never culled
        mars.renderOrder = -1000
        mars.noProbe = true
        marsPosition = marsDir * D
        let up = V3(0, 1, 0)
        let toward = marsDir
        let skyUp = simd_normalize(up - toward * simd_dot(up, toward))
        marsPole = simd_normalize(simd_quatf(angle: 20 * .pi / 180, axis: toward).act(skyUp))
        // Frame: local +y the pole, +z away from the viewer (pole and view are perpendicular), spun about +y.
        let ex = simd_normalize(simd_cross(marsPole, toward))
        marsFrame = simd_float4x4(basisX: ex, y: marsPole, z: simd_cross(ex, marsPole), position: .zero)
        mars.bind = { [unowned self] ctx, _ in
            if ctx.isShadow { return }
            var u = UniformWriter()
            u.vec(self.sunDir, Float(SUN_INTENSITY))
            u.vec(self.marsPole, self.marsMap != nil ? 1 : 0)
            u.vec(V4(self.marsTexel.x, self.marsTexel.y, 0, 0))
            u.floats.withUnsafeBytes { ctx.encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3) }
            ctx.encoder.setFragmentTexture(self.marsMap ?? GPU.shared.white, index: 10)
            ctx.encoder.setFragmentSamplerState(GPU.shared.skySampler, index: 5)
        }
        items.append(mars)
        setMarsSpin(phase * Double.pi * 2)

        // The celestial sphere's turn (phobos.skyOrientation): the catalogue and the Milky Way are in ICRS.
        let Q = skyOrientation(D3(Double(marsDir.x), Double(marsDir.y), Double(marsDir.z)), D3(Double(sunDir.x), Double(sunDir.y), Double(sunDir.z))).map { Float($0) }
        skyMatrix = simd_float4x4(columns: (V4(Q[0], Q[3], Q[6], 0), V4(Q[1], Q[4], Q[7], 0), V4(Q[2], Q[5], Q[8], 0), V4(0, 0, 0, 1)))
        washMarsCos = Float(cos(((marsAngularDiameter() / 2 + 3) * Double.pi) / 180))

        // Stars: the Hipparcos catalogue (118,000 stars to V 12), or without it a made-up sky of a few thousand.
        // Per star: (position, magnitude), (colour, 0).
        var packed: [V4] = []
        let N: Int
        if let cat = data.stars {
            N = cat.count
            packed.reserveCapacity(N * 2)
            for i in 0..<N {
                packed.append(V4(cat.dir[i * 3] * D, cat.dir[i * 3 + 1] * D, cat.dir[i * 3 + 2] * D, cat.mag[i]))
                packed.append(V4(cat.color[i * 3], cat.color[i * 3 + 1], cat.color[i * 3 + 2], 0))
            }
        } else {
            N = 3500
            for _ in 0..<N {
                let u = rng.range(-1, 1), a = rng.range(0, Double.pi * 2), s = (1 - u * u).squareRoot()
                let mag = 1 + 6 * pow(rng.next(), 0.3) // most faint
                packed.append(V4(Float(cos(a) * s) * D, Float(u) * D, Float(sin(a) * s) * D, Float(mag)))
                packed.append(V4(0.95, 0.95, 0.95, 0))
            }
        }
        let starBuffer = GPU.shared.buffer(packed)
        let sm = Material("stars")
        sm.instancedVertex = "starVertex"
        sm.fragment = "starFragment"
        // Depth-tested at the far plane (see the header): the web version's stars are drawn first, untested.
        sm.depthTest = true
        sm.depthWrite = false
        sm.blend = .additive
        sm.side = .double
        sm.castShadow = false
        stars = Item(Geometry.plane(2, 2), sm, name: "stars")
        stars.localRadius = 0
        stars.renderOrder = -1002
        stars.noProbe = true
        // One instance per star; the standard instance buffer is not read (starVertex takes `starBuffer`).
        stars.instances = GPU.shared.buffer([Float](repeating: 0, count: 4))
        stars.instanceCount = N
        if data.stars != nil { stars.model = skyMatrix }
        stars.bind = { [unowned self] ctx, _ in
            if ctx.isShadow { return }
            ctx.encoder.setVertexBuffer(starBuffer, offset: 0, index: 4)
            var u = self.wash(STAR_GAIN)
            ctx.encoder.setVertexBytes(&u, length: MemoryLayout<V4>.stride * 3, index: 5)
        }
        items.append(stars)

        // The Milky Way, shown once its map arrives. SphereGeometry's uv u runs RA 180 -> -180 (the map's RA 0 is
        // its centre, RA rising to the left) round local +y; P takes that local frame to ICRS (x, z, y).
        let mm = Material("milkyway")
        mm.vertex = "milkyWayVertex"
        mm.fragment = "milkyWayFragment"
        mm.depthTest = true
        mm.depthWrite = false
        mm.side = .double
        mm.blend = .additive
        mm.castShadow = false
        milkyWay = Item(Geometry.sphere(radius: D, widthSegments: 128, heightSegments: 64), mm, name: "milkyway")
        milkyWay.localRadius = 0
        milkyWay.noProbe = true
        // Unlike the rest of the sky it draws after the opaque scene, depth-tested at the far plane, so a room
        // with no view out pays nothing for it. It adds nothing over Mars or the sun (skyWash), so it needs no
        // depth of theirs.
        milkyWay.renderOrder = 900
        milkyWay.visible = false
        let P = simd_float4x4(columns: (V4(1, 0, 0, 0), V4(0, 0, 1, 0), V4(0, 1, 0, 0), V4(0, 0, 0, 1)))
        milkyWay.model = skyMatrix * P
        milkyWay.bind = { [unowned self] ctx, _ in
            if ctx.isShadow { return }
            var u = self.wash(MW_GAIN)
            ctx.encoder.setFragmentBytes(&u, length: MemoryLayout<V4>.stride * 3, index: 3)
            ctx.encoder.setFragmentTexture(self.mwMap ?? GPU.shared.white, index: 10)
            ctx.encoder.setFragmentSamplerState(GPU.shared.skySampler, index: 5)
        }
        items.append(milkyWay)
    }

    /// `SkyWash` in the shaders: Mars, the sun (w = the stars' point scale), the gain.
    private func wash(_ gain: Float) -> (V4, V4, V4) {
        (V4(marsDir, washMarsCos), V4(sunDir, pixelRatio), V4(gain, 0, 0, 0))
    }

    func setMarsSpin(_ a: Double) {
        marsSpinD = a
        marsSpin = Float(a)
        var m = marsFrame * simd_float4x4(rotationY: Float(a))
        m.columns.3 = V4(marsPosition, 1)
        mars.model = m
    }

    // ---- sun ----
    private func buildSun() {
        let D = Float(SKY_DISTANCE)
        // The shadow box: the base and SHADOW_MARGIN round it, from below the façades' feet to above the roofs.
        let b = terrain.bounds
        shadowBox = PlanBounds(x0: b.x0 - SHADOW_MARGIN, z0: b.z0 - SHADOW_MARGIN, x1: b.x1 + SHADOW_MARGIN, z1: b.z1 + SHADOW_MARGIN)
        let box = shadowBox
        let c = V3(Float((box.x0 + box.x1) / 2), 0, Float((box.z0 + box.z1) / 2))
        let position = c + sunDir * 400
        // Fit the orthographic shadow camera to the box's corners in light space.
        let view = simd_float4x4(lookAt: position, target: c)
        var x0 = Float.infinity, x1 = -Float.infinity, y0 = Float.infinity, y1 = -Float.infinity, z0 = Float.infinity, z1 = -Float.infinity
        for x in [box.x0, box.x1] {
            for y in [-9.0, 17.0] {
                for z in [box.z0, box.z1] {
                    let p = view.point(V3(Float(x), Float(y), Float(z)))
                    x0 = min(x0, p.x); x1 = max(x1, p.x); y0 = min(y0, p.y); y1 = max(y1, p.y); z0 = min(z0, p.z); z1 = max(z1, p.z)
                }
            }
        }
        let near = max(0.1, -z1 - 1), far = -z0 + 1
        sunShadowMatrix = simd_float4x4(orthoLeft: x0, right: x1, bottom: y0, top: y1, near: near, far: far) * view
        shadowDirty = true // static base: re-rendered only when something in the box changes

        // The sun's disc (0.35° from Mars's distance), with a glow.
        // A quad 12° across; the shader measures the disc (0.18° radius) in the quad's metres.
        let q = 12 * (Float.pi / 180) * D
        let m = Material("sun-disc")
        m.vertex = "sunDiscVertex"
        m.fragment = "sunDiscFragment"
        // Depth-tested at the far plane (see the header).
        m.depthTest = true
        m.depthWrite = false
        m.blend = .additive
        m.side = .double
        m.castShadow = false
        sunDisc = Item(Geometry.plane(q, q), m, name: "sun-disc")
        // lookAt(0, 0, 0): local +z (the plane's face) points back at the viewer.
        let z = -sunDir
        let x = simd_normalize(simd_cross(V3(0, 1, 0), z))
        sunDisc.model = simd_float4x4(basisX: x, y: simd_cross(z, x), z: z, position: sunDir * D)
        sunDisc.localRadius = 0
        sunDisc.renderOrder = -1001
        sunDisc.noProbe = true
        let disc = V4((0.18 * Float.pi / 180) * D, q / 2, 0, 0)
        sunDisc.bind = { ctx, _ in
            if ctx.isShadow { return }
            var u = disc
            ctx.encoder.setFragmentBytes(&u, length: MemoryLayout<V4>.stride, index: 3)
        }
        items.append(sunDisc)
    }

    /// Ask for one re-render of the sun's shadow map (in the next per-frame shadow update).
    func refreshShadow() { shadowDirty = true }

    // ---- ground ----

    /// Split an indexed geometry into items by `key(x, z)` of each triangle's centroid. Every chunk shares the
    /// vertex buffers (uploaded once) and has its own index buffer and bounding sphere, so each can be culled.
    private func chunked(_ geo: MeshData, _ extra: [V2], _ material: OutdoorMaterial, _ name: String, _ key: (Float, Float) -> String) -> [Item] {
        let pos = geo.positions, idx = geo.indices
        var order: [String] = []
        var lists: [String: [UInt32]] = [:]
        for t in stride(from: 0, to: idx.count, by: 3) {
            let a = idx[t], b = idx[t + 1], c = idx[t + 2]
            let pa = pos[Int(a)], pb = pos[Int(b)], pc = pos[Int(c)]
            let k = key((pa.x + pb.x + pc.x) / 3, (pa.z + pb.z + pc.z) / 3)
            if lists[k] == nil { order.append(k) }
            lists[k, default: []] += [a, b, c]
        }
        let shared = geo.upload()
        let extraBuffer = GPU.shared.buffer(extra)
        let bind = material.bind(extra: extraBuffer)
        var out: [Item] = []
        for k in order {
            let list = lists[k]!
            var lo = pos[Int(list[0])], hi = lo
            for i in list { lo = simd_min(lo, pos[Int(i)]); hi = simd_max(hi, pos[Int(i)]) }
            let item = Item(GPUMesh(vertices: shared.vertices, indices: GPU.shared.buffer(list), count: list.count), material.material, name: name)
            item.localCenter = (lo + hi) / 2
            item.localRadius = max(simd_length(hi - lo) / 2, 1e-4)
            item.model = matrix_identity_float4x4 // marks the bounds for recomputing
            item.bind = bind
            out.append(item)
        }
        return out
    }

    private func buildTerrain() {
        let T = terrain!, b = T.bounds
        // Footprint mask: 5 cm pixels over the base's box, white where the level draws its own floor.
        let fp = T.footprint
        let mx0 = b.x0 - 1, mz0 = b.z0 - 1, mw = b.x1 - b.x0 + 2, mh = b.z1 - b.z0 + 2
        let cw = min(4096, Int((mw / MASK_RES).rounded(.up))), ch = min(4096, Int((mh / MASK_RES).rounded(.up)))
        let canvas = Canvas(cw, ch, gray: true)
        let g = canvas.ctx
        g.setFillColor(gray: 0, alpha: 1)
        g.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
        g.setFillColor(gray: 1, alpha: 1)
        for s in fp {
            g.beginPath()
            for (i, p) in s.poly.enumerated() {
                let pt = CGPoint(x: ((p[0] - mx0) / mw) * Double(cw), y: ((p[1] - mz0) / mh) * Double(ch))
                if i > 0 { g.addLine(to: pt) } else { g.move(to: pt) }
            }
            g.closePath()
            g.fillPath()
        }
        // The canvas's row 0 is z = mz0 (v = 0); nearest, no mipmaps.
        let bytes = Array(UnsafeBufferPointer(start: canvas.data, count: cw * ch))
        let tex = GPU.shared.data(bytes, width: cw, height: ch, channels: 1, mipmaps: false)
        maskTex = tex
        let mask = OutdoorMaterial.Mask(texture: tex, min: V2(Float(mx0), Float(mz0)), size: V2(Float(mw), Float(mh)))
        let ground = T.ground
        nearMat = OutdoorMaterial(self, name: "terrain-near", tint: STAND_IN, mask: mask, antiTile: true, ground: ground)
        farMat = OutdoorMaterial(self, name: "terrain-far", tint: STAND_IN, antiTile: true, ground: ground)
        // With the real ground, vertex normals are the smooth base shape's (grooves, ridges, pad, basins, the
        // sphere) and the shader tilts them by the scan's own 2 m normals, times the relief weight: the far mesh's
        // rings are tens of metres apart out there, but its craters still catch the light. Without it the normals
        // are the mesh's own.
        func sampleAt(_ x: Double, _ z: Double) -> (y: Double, base: Double, w: Double, k: Double) {
            if ground == nil { return (T.height(x, z), 0, 0, T.shade(x, z)) }
            let e = T.sample(x, z)
            return (e.base + e.scan * e.weight, e.base, e.weight, 1)
        }
        func normalsFrom(_ geo: inout MeshData, _ baseY: [Float]) {
            if ground == nil { geo.computeVertexNormals(); return }
            let real = geo.positions
            for i in baseY.indices { geo.positions[i].y = baseY[i] }
            geo.computeVertexNormals()
            for i in baseY.indices { geo.positions[i].y = real[i].y }
        }

        // Near grid.
        let gx0 = (b.x0 - NEAR_MARGIN).rounded(.down), gz0 = (b.z0 - NEAR_MARGIN).rounded(.down)
        let gx1 = (b.x1 + NEAR_MARGIN).rounded(.up), gz1 = (b.z1 + NEAR_MARGIN).rounded(.up)
        let nx = Int(((gx1 - gx0) / NEAR_STEP).rounded()) + 1, nz = Int(((gz1 - gz0) / NEAR_STEP).rounded()) + 1
        nearRect = PlanBounds(x0: gx0, z0: gz0, x1: gx0 + Double(nx - 1) * NEAR_STEP, z1: gz0 + Double(nz - 1) * NEAR_STEP)
        var near = MeshData()
        var extra: [V2] = [] // (vertex colour, relief weight)
        var baseY: [Float] = []
        for j in 0..<nz {
            for i in 0..<nx {
                let x = gx0 + Double(i) * NEAR_STEP, z = gz0 + Double(j) * NEAR_STEP
                let s = sampleAt(x, z)
                near.positions.append(V3(Float(x), Float(s.y), Float(z)))
                near.uvs.append(V2(Float(x / 2), Float(z / 2)))
                extra.append(V2(Float(s.k), Float(s.w)))
                baseY.append(Float(s.base))
            }
        }
        for j in 0..<(nz - 1) {
            for i in 0..<(nx - 1) {
                let a = UInt32(j * nx + i), bb = a + 1, c = a + UInt32(nx), d = c + 1
                near.indices += [a, c, bb, bb, c, d]
            }
        }
        normalsFrom(&near, baseY)
        // Skirt: the grid's rim dropped 1.5 m, so the far mesh's differently spaced edge never shows a crack.
        var rim: [Int] = []
        for i in 0..<nx { rim.append(i) }
        for j in 1..<nz { rim.append(j * nx + nx - 1) }
        for i in stride(from: nx - 2, through: 0, by: -1) { rim.append((nz - 1) * nx + i) }
        for j in stride(from: nz - 2, through: 1, by: -1) { rim.append(j * nx) }
        rim.append(0)
        let base = near.positions.count
        for v in rim {
            let p = near.positions[v]
            near.positions.append(V3(p.x, p.y - 1.5, p.z))
            near.uvs.append(near.uvs[v])
            near.normals.append(near.normals[v])
            extra.append(extra[v])
        }
        for k in 0..<(rim.count - 1) {
            let a = UInt32(rim[k]), bb = UInt32(rim[k + 1]), c = UInt32(base + k), d = UInt32(base + k + 1)
            near.indices += [a, bb, c, bb, d, c, a, c, bb, bb, c, d] // both windings: it is seen from outside only, either way
        }
        // Tiles of 40 m sharing the one vertex buffer, so the frustum (main view, mirror, probe faces) culls them.
        let nearItems = chunked(near, extra, nearMat, "terrain-near") { x, z in "\(Int((x / 40).rounded(.down))),\(Int((z / 40).rounded(.down)))" }

        // Far: polar rings from the grid's edge out to TERRAIN_REACH, widening with distance.
        let cx = (nearRect.x0 + nearRect.x1) / 2, cz = (nearRect.z0 + nearRect.z1) / 2
        let hw = (nearRect.x1 - nearRect.x0) / 2, hh = (nearRect.z1 - nearRect.z0) / 2
        let r0 = min(hw, hh) * 0.6
        var far = MeshData()
        var fextra: [V2] = []
        var fbase: [Float] = []
        for i in 0...FAR_RINGS {
            let ri = r0 * pow(TERRAIN_REACH / r0, Double(i) / Double(FAR_RINGS))
            for j in 0..<FAR_SEGMENTS {
                let a = (Double(j) / Double(FAR_SEGMENTS)) * Double.pi * 2, ca = cos(a), sa = sin(a)
                let edge = min(abs(ca) > 1e-9 ? hw / abs(ca) : Double.infinity, abs(sa) > 1e-9 ? hh / abs(sa) : Double.infinity)
                let r = max(ri, edge)
                let x = cx + ca * r, z = cz + sa * r
                let s = sampleAt(x, z)
                far.positions.append(V3(Float(x), Float(s.y), Float(z)))
                far.uvs.append(V2(Float(x / 2), Float(z / 2)))
                fextra.append(V2(Float(s.k), Float(s.w)))
                fbase.append(Float(s.base))
            }
        }
        for i in 0..<FAR_RINGS {
            for j in 0..<FAR_SEGMENTS {
                let j1 = (j + 1) % FAR_SEGMENTS
                let a = UInt32(i * FAR_SEGMENTS + j), bb = UInt32(i * FAR_SEGMENTS + j1), c = a + UInt32(FAR_SEGMENTS), d = bb + UInt32(FAR_SEGMENTS)
                far.indices += [a, bb, c, bb, d, c] // counter-clockwise seen from above
            }
        }
        normalsFrom(&far, fbase)
        let fcx = Float(cx), fcz = Float(cz)
        let farItems = chunked(far, fextra, farMat, "terrain-far") { x, z in
            "\(Int((((atan2(z - fcz, x - fcx) + Float.pi) / (2 * Float.pi)) * 16).rounded(.down)))"
        }
        for m in nearItems + farItems {
            m.receiveShadow = true
            m.castShadow = false
            m.sector = envSector
            m.noProbe = true // the outdoor shader takes no probe
            items.append(m)
        }
    }

    // ---- the base from outside ----
    private func buildShell() {
        shellMat = Material(hex: 0x6e6c68, roughness: 0.9, name: "shell")
        let g1 = quadGeometry(shell.quads), g2 = roofGeometry(shell.roofs)
        shellMeshes = [g1, g2].filter { !$0.indices.isEmpty }.map { Item($0, shellMat, name: "shell", keep: true) }
        for m in shellMeshes {
            m.castShadow = true
            m.receiveShadow = true
            m.sector = envSector
            items.append(m)
        }
    }

    // ---- boulders ----
    private func buildBoulders() {
        items.removeAll { it in boulders.contains { $0 === it } }
        boulders.removeAll()
        // Near rocks: the two code-built shapes (vertex-coloured hollows). Far rocks (tens of pixels at most): a
        // lumpy 320-triangle stand-in. All wear the regolith scan, triplanar, once it arrives (setAsset).
        if rocks["lo"] == nil { rocks["lo"] = lowPolyRock() }
        for k in ["a", "b", "lo"] {
            if rockMats[k] == nil { rockMats[k] = OutdoorMaterial(self, name: "boulder-\(k)", tint: ROCK_STAND_IN, triplanar: ROCK_TRIPLANAR) }
            if rockMeshes[k] == nil {
                let rock = rocks[k]!
                // (vertex colour, relief weight): the far lump has no vertex colours.
                rockMeshes[k] = (rock.geo.upload(), GPU.shared.buffer(rock.shade.map { V2($0, 0) }))
            }
        }
        // Planar shadow: the rock flattened onto its ground plane along the sun, multiplied into the ground once
        // (front faces only, and the depth test stops a second layer at the same depth). The web version blends
        // with (zero, source colour); black at an opacity of 1 - SHADOW_TINT leaves the same share of the ground.
        if planarMat == nil {
            let m = Material.basic(V3.zero, name: "boulder-shadows")
            m.opacity = 1 - SHADOW_TINT
            m.blend = .alpha
            m.depthWrite = true
            m.depthBias = -4 // polygonOffsetUnits
            m.slopeBias = -2 // polygonOffsetFactor
            m.castShadow = false
            planarMat = m
        }
        let L = sunDir
        struct Placed { var m: simd_float4x4; var n: V3; var g: V3 }
        var order: [String] = []
        var groups: [String: (model: String, near: Bool, list: [Placed])] = [:]
        let T = terrain!
        for r in boulderPlan {
            let model = r.model
            let S = rocks[model]!
            let k = Float(r.size) / S.extent
            let q = simd_quatf(euler: V3(Float(r.tiltX), Float(r.yaw), Float(r.tiltZ)), order: "YXZ")
            // Centre over (x, z); bottom at the planned base height (already sunk a fifth of the size).
            let p = V3(Float(r.x) - S.centre.x * k, Float(r.y) - S.minY * k, Float(r.z) - S.centre.z * k)
            let m4 = compose(p, q, V3(k, k, k))
            // Chunks for culling: near rocks by 40 m tile, far ones by sixth of the compass round the base.
            let quadrant = r.near ? "n\(Int((r.x / 40).rounded(.down))),\(Int((r.z / 40).rounded(.down)))"
                : "\(Int((((atan2(r.z - T.center[1], r.x - T.center[0]) + Double.pi) / (Double.pi * 2)) * 6).rounded(.down)))"
            let key = "\(model)|\(quadrant)"
            if groups[key] == nil { groups[key] = (model, r.near, []); order.append(key) }
            // Ground plane under the rock, from the heightfield's slope.
            func h(_ x: Double, _ z: Double) -> Double { T.height(x, z) }
            let d = max(0.5, r.size)
            let n = simd_normalize(V3(Float(h(r.x - d, r.z) - h(r.x + d, r.z)), Float(2 * d), Float(h(r.x, r.z - d) - h(r.x, r.z + d))))
            let g0 = h(r.x, r.z)
            groups[key]!.list.append(Placed(m: m4, n: n, g: V3(Float(r.x), Float(g0), Float(r.z))))
        }
        for key in order {
            let gr = groups[key]!
            let S = rocks[gr.model]!, mesh = rockMeshes[gr.model]!, mat = rockMats[gr.model]!
            let im = Item(mesh.mesh, mat.material, name: "boulders")
            // The instances' bounding sphere (InstancedMesh.computeBoundingSphere): every rock's own, together.
            var lo = V3(repeating: .infinity), hi = V3(repeating: -.infinity)
            var spheres: [(V3, Float)] = []
            for it in gr.list {
                let c = it.m.point(S.centre), rr = S.radius * simd_length(it.m.columns.0)
                spheres.append((c, rr))
                lo = simd_min(lo, c - V3(repeating: rr)); hi = simd_max(hi, c + V3(repeating: rr))
            }
            let centre = (lo + hi) / 2
            let radius = spheres.reduce(Float(0)) { max($0, simd_distance($1.0, centre) + $1.1) }
            im.setInstances(gr.list.map { ItemInstance(model: $0.m) }, bounds: (centre, radius))
            im.castShadow = gr.near
            im.receiveShadow = true
            im.sector = envSector
            im.noProbe = true
            im.bind = mat.bind(extra: mesh.extra)
            boulders.append(im)
            if gr.near { continue }
            // Planar projection along L onto the plane through g with normal n: p' = p - L (n·(p - g)) / (n·L).
            let sh = Item(mesh.mesh, planarMat!, name: "boulder-shadows")
            let flat: [ItemInstance] = gr.list.map { it in
                let nl = max(simd_dot(it.n, L), 0.05), d0 = simd_dot(it.n, it.g)
                let n = it.n
                // Rows of the web version's matrix, each already divided by nl (w stays 1).
                let rows = [
                    V4(nl - L.x * n.x, -L.x * n.y, -L.x * n.z, L.x * d0) / nl,
                    V4(-L.y * n.x, nl - L.y * n.y, -L.y * n.z, L.y * d0) / nl,
                    V4(-L.z * n.x, -L.z * n.y, nl - L.z * n.z, L.z * d0) / nl,
                    V4(0, 0, 0, 1),
                ]
                let P = simd_float4x4(rows: rows)
                return ItemInstance(model: P * it.m)
            }
            sh.setInstances(flat) // never culled: flattened matrices make a poor bounding sphere; there are only a few
            sh.renderOrder = 5 // after the ground it darkens
            sh.castShadow = false
            sh.noProbe = true
            boulders.append(sh)
        }
        items += boulders
        refreshShadow()
    }

    /// An asset arrived (see the header): `kind` "image" or "material", `name` its manifest name. Returns true
    /// when the probes should be re-baked.
    @discardableResult func setAsset(_ kind: String, _ name: String) -> Bool {
        let assets = Assets.shared
        if kind == "image" && name == "mars", let t = assets.image("mars"), !assets.isFallback("image.mars") {
            marsMap = t
            marsTexel = V2(1 / Float(t.width), 1 / Float(t.height))
            return true
        }
        if kind == "image" && name == "milkyway", let t = assets.image("milkyway"), !assets.isFallback("image.milkyway") {
            mwMap = t
            milkyWay.visible = true
            return true
        }
        if kind == "image" && (name == "ground-albedo" || name == "ground-normal"), terrain.ground != nil,
           let t = assets.image(name), !assets.isFallback("image.\(name)") {
            for m in [nearMat!, farMat!] {
                if name == "ground-albedo" { m.groundAlbedo = t } else { m.groundNormal = t }
            }
            return true
        }
        if kind == "material" && name == "mat:regolith", let maps = assets.material(name), !assets.isFallback("\(name).color") {
            for m in [nearMat!, farMat!] {
                m.setMaps(maps.color, maps.normal)
                m.tint = REGOLITH_TINT
            }
            // The rocks wear the same scan (the far ones too small to need its normals).
            for (k, m) in rockMats {
                m.setMaps(maps.color, k == "lo" ? nil : maps.normal)
                m.tint = ROCK_TINT
            }
            return true
        }
        if kind == "material" && name == "mat:concrete-stained", let maps = assets.material(name), !assets.isFallback("\(name).color") {
            let mat = Materials.makeMaterial(name, maps, nil)
            for m in shellMeshes { m.material = mat }
            return true
        }
        return false
    }

    /// The web version hands the sun's shadow map to the outdoor materials here. The renderer binds the map
    /// and its matrix for every lit draw (texture 4, `Lights`), so there is nothing to hand over.
    func syncShadow() {}

    func update(_ dt: Double, _ camera: Camera) {
        _ = camera
        syncShadow()
        setMarsSpin(marsSpinD + (dt * Double.pi * 2) / MARS_TURN_S)
    }
}
