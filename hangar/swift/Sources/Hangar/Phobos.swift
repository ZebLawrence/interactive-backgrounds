import Foundation
import simd

// Hangar — Phobos plan: where Mars and the sun hang, how the base meets the ground outside, and the shape of
// that ground. Pure: no Metal (Sky.swift builds the GPU side). As the web version's phobos.js.
//
// Sectors fall in three classes. Exterior: open to the sky and not a courtyard (the ring round the west pit,
// the pit, the ground below the exit window); courtyard: open to the sky, walled; interior: the rest.
// Where a wall of an open sector has nothing of the base behind it, it is the edge of the world in the traced
// map: an exterior one goes (the terrain runs on), a courtyard one becomes a parapet you can see over.
//
// Terrain: a heightfield on a sphere of Phobos's radius (11 km), so ground drops away from the base as
// R - sqrt(R² - r²): 183 m at 2 km, and seen from eye height (1.7 m) the horizon is about 190 m out. On it:
// fBm relief that grows with distance, craters on a power law, a family of parallel grooves (Phobos's
// signature) and, between 0.5 and 1.9 km, broad ridges big enough to break the horizon, held low towards Mars
// so the near horizon under it curves away clean. Every far feature tapers to nothing before the mesh ends.
// Near the base the ground is a flat pad just below the courtyard; inside an exterior sector it is that
// sector's floor exactly, and it ramps out of that basin over 25 m.
//
// With the real ground (decodeGround), its measured heights replace the made-up craters and fBm: a 4 km
// square of the Moon's Descartes highlands centred on the base and turned to a seeded angle, plus the
// grooves, the far ridges and the sphere's drop. reliefWeight(x, z) says how much of the scan a point wears
// (0 on the pad and in the exterior basins, 1 out on the open ground), so Sky.swift can light the scan's own
// normals over the coarser far mesh; baseHeight is the ground without it.

let PHOBOS_RADIUS = 11000.0 // m
let MARS_RADIUS = 3390e3 // m
let MARS_DISTANCE = 9376e3 // m, Phobos's orbit from Mars's centre
let MARS_ELEVATION = 25.0 // degrees above the horizontal
let SUN_ELEVATION = 30.0 // degrees
let SUN_INTENSITY = 6.0
let SUN_FROM_MARS = 100.0 // degrees of azimuth between Mars and the sun: a lit limb and a terminator
let PARAPET = 1.1 // m above the courtyard floor
let PARAPET_THICK = 0.3
let PAD = -0.9 // m: the ground just outside the base
let SHELL_BOTTOM = -8.0 // m: façades reach down into the ground
let ROOF_THICK = 0.5
let LOW_BUILDING = 4.0 // m above the courtyard floor: lower blocks keep their own roofline
let TERRAIN_REACH = 2000.0 // m from the base centre
// The real ground (ground.bin, tools/prepare-sky-ground.py): an LROC NAC terrain model of the Apollo 16
// site, GROUND_N x GROUND_N int16 heights in cm on GROUND_STEP m posts, its regional tilt removed.
let GROUND_N = 2048
let GROUND_STEP = 2.0 // m

private let DEG = Double.pi / 180
@inline(__always) private func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = min(1, max(0, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)
}

/// Mars's apparent diameter in degrees (42.3 from Phobos).
func marsAngularDiameter() -> Double { 2 * asin(MARS_RADIUS / MARS_DISTANCE) / DEG }
/// Distance in m to the horizon for an eye `h` m above a sphere of Phobos's radius.
func horizonDistance(_ h: Double) -> Double { (2 * PHOBOS_RADIUS * h + h * h).squareRoot() }
/// How far the surface has dropped below the tangent plane `r` m out.
func curvatureDrop(_ r: Double) -> Double { let R = PHOBOS_RADIUS; return R - max(R * R - r * r, 0).squareRoot() }

/// "interior", "courtyard" or "exterior".
func sectorClass(_ s: Sector) -> String {
    if !s.has("sky") { return "interior" }
    return s.has("courtyard") ? "courtyard" : "exterior"
}

/// Unit [x, z] normal of wall a→b pointing away from its front sector.
private func outward(_ w: Wall) -> D2 {
    let ax = w.a[0], az = w.a[1], bx = w.b[0], bz = w.b[1]
    var len = hypot(bx - ax, bz - az)
    if len == 0 { len = 1 }
    return D2(-(bz - az) / len, (bx - ax) / len)
}

/// The sector of the base lying within 3 m behind one-sided wall `w`, or nil.
func backedWall(_ level: Level, _ w: Wall) -> Sector? {
    let n = outward(w)
    for t in [0.1, 0.3, 0.5, 0.7, 0.9] {
        let x = w.a[0] + (w.b[0] - w.a[0]) * t, z = w.a[1] + (w.b[1] - w.a[1]) * t
        for d in [0.3, 1, 2, 3] {
            for s in level.sectors where s.id != w.front && insidePoly(s.poly, x + n[0] * d, z + n[1] * d) { return s }
        }
    }
    return nil
}

/// `openEdges`' result. The JavaScript's Sets and Maps of walls, kept as arrays in insertion order (the
/// order feeds sums and the shell's quad order), with identity look-ups beside them.
struct OpenEdges {
    /// Exterior edges of the world, removed.
    var dropped: [Wall] = []
    /// Courtyard edges, cut to PARAPET.
    var parapets: [Wall] = []
    /// Walls that stay because a building stands just behind them: the wall and that building's sector.
    var backed: [(w: Wall, b: Sector)] = []
    /// Walls cut down to a low building's roof: the wall and its new top (m).
    var lowered: [(w: Wall, top: Double)] = []

    func isDropped(_ w: Wall) -> Bool { dropped.contains { $0 === w } }
    func isParapet(_ w: Wall) -> Bool { parapets.contains { $0 === w } }
    func loweredTop(_ w: Wall) -> Double? { lowered.first { $0.w === w }?.top }
    /// `new Set([...dropped, ...parapets, ...lowered.keys()])`: every wall that no longer stands full height.
    var gone: [Wall] { dropped + parapets + lowered.map { $0.w } }
    func isGone(_ w: Wall) -> Bool { isDropped(w) || isParapet(w) || loweredTop(w) != nil }
}

/// Which one-sided walls open up: `dropped` (exterior edges of the world, removed) and `parapets` (courtyard
/// edges, cut to PARAPET). Walls are those of level.walls (compare by identity).
func openEdges(_ level: Level) -> OpenEdges {
    var e = OpenEdges()
    for w in level.walls {
        if w.back != nil || w.kind != "solid" { continue }
        let front = level.byId[w.front]!
        let cls = sectorClass(front)
        if cls == "interior" { continue }
        let b = backedWall(level, w)
        // A courtyard wall in front of a low building (the tunnels) comes down to that building's roof: a
        // full-height wall there would be a free-standing fin, or turn the tunnel into a tower.
        if let b, cls == "courtyard", sectorClass(b) == "interior", b.ceil + ROOF_THICK - front.floor < LOW_BUILDING {
            e.lowered.append((w, max(front.floor + PARAPET, b.ceil + ROOF_THICK)))
        } else if let b {
            e.backed.append((w, b))
        } else if cls == "exterior" {
            e.dropped.append(w)
        } else {
            e.parapets.append(w)
        }
    }
    // Likewise the wall over a low opening from the courtyard (the tunnel mouth): it stops at the tunnel's roof.
    for w in level.walls {
        if w.kind != "upper" || sectorClass(level.byId[w.front]!) != "courtyard" { continue }
        let b = level.byId[w.back!]!, front = level.byId[w.front]!
        if sectorClass(b) == "interior" && b.ceil + ROOF_THICK - front.floor < LOW_BUILDING {
            let top = b.ceil + ROOF_THICK
            if let i = e.lowered.firstIndex(where: { $0.w === w }) { e.lowered[i].top = top } else { e.lowered.append((w, top)) }
        }
    }
    return e
}

/// Where Mars hangs: the way the windows look (every `window` poi's look direction, as unit vectors) and the
/// way the courtyard opens (its parapets' outward normals, length-weighted to one unit), summed. Returns the
/// unit direction [x, y, z] at MARS_ELEVATION and its horizontal part [x, z].
func marsDirection(_ level: Level, _ edges: OpenEdges? = nil) -> (dir: D3, flat: D2) {
    let edges = edges ?? openEdges(level)
    var sx = 0.0, sz = 0.0
    for p in level.pois {
        if p.kind != "window" { continue }
        let dx = p.look[0] - p.x, dz = p.look[2] - p.z, l = hypot(dx, dz)
        if l > 1e-6 { sx += dx / l; sz += dz / l }
    }
    var px = 0.0, pz = 0.0, total = 0.0
    for w in edges.parapets {
        let len = hypot(w.b[0] - w.a[0], w.b[1] - w.a[1])
        let n = outward(w)
        px += n[0] * len; pz += n[1] * len; total += len
    }
    if total > 0 { sx += px / total; sz += pz / total }
    var l = hypot(sx, sz)
    if l < 1e-6 { sx = 0; sz = 1; l = 1 }
    let h = D2(sx / l, sz / l)
    let e = MARS_ELEVATION * DEG
    return (D3(h[0] * cos(e), sin(e), h[1] * cos(e)), h)
}

/// The sun: SUN_FROM_MARS degrees of azimuth to one side of Mars (`side` ±1), SUN_ELEVATION up.
func sunDirection(_ marsFlat: D2, _ side: Double = 1) -> D3 {
    let a = atan2(marsFlat[1], marsFlat[0]) + side * SUN_FROM_MARS * DEG
    let e = SUN_ELEVATION * DEG
    return D3(cos(a) * cos(e), sin(e), sin(a) * cos(e))
}

/// A polygon edge keyed on its end points to a tenth of a millimetre (the JavaScript keys on toFixed strings).
private struct PhobosEdgeKey: Hashable {
    let ax: Int, az: Int, bx: Int, bz: Int
    init(_ a: D2, _ b: D2, _ scale: Double = 1e4) {
        ax = Int((a[0] * scale).rounded()); az = Int((a[1] * scale).rounded())
        bx = Int((b[0] * scale).rounded()); bz = Int((b[1] * scale).rounded())
    }
}

/// Sectors the sun can reach: the open sectors, the window sills, and every sector of a room (lightplan's
/// rooms) that shares an edge with one of those, since sun through a window or an open side lands on that
/// room's floor and walls. Everywhere else is behind a ceiling and walls, and its surfaces skip the sun's
/// light and shadow lookup entirely (scene.assignProbes, Ruling R22).
func sunlitSectors(_ level: Level) -> Set<String> {
    func open(_ s: Sector) -> Bool { s.has("sky") || s.has("window") }
    var lit = Set(level.sectors.filter(open).map { $0.id })
    let rooms = lightRooms(level)
    var owner: [PhobosEdgeKey: Sector] = [:]
    for s in level.sectors { for (i, a) in s.poly.enumerated() { owner[PhobosEdgeKey(a, s.poly[(i + 1) % s.poly.count])] = s } }
    var litRooms = Set<Int>()
    for s in level.sectors {
        if !open(s) { continue }
        for (i, a) in s.poly.enumerated() {
            if let t = owner[PhobosEdgeKey(s.poly[(i + 1) % s.poly.count], a)], !open(t) {
                lit.insert(t.id)
                if let r = rooms[t.id] { litRooms.insert(r) }
            }
        }
    }
    for s in level.sectors { if let r = rooms[s.id], litRooms.contains(r) { lit.insert(s.id) } }
    return lit
}

// ---- the base seen from outside ---------------------------------------------------------------------------

private func shellQuad(_ a: D2, _ b: D2, _ y0: Double, _ y1: Double, _ sector: String, _ tile: Double = 2) -> WallQuad {
    let len = hypot(b[0] - a[0], b[1] - a[1])
    let l = len == 0 ? 1 : len
    let n = D3((b[1] - a[1]) / l, 0, -(b[0] - a[0]) / l) // into the left of a→b (wallQuads' rule)
    return WallQuad(corners: [D3(a[0], y0, a[1]), D3(b[0], y0, b[1]), D3(b[0], y1, b[1]), D3(a[0], y1, a[1])],
                    uv: [D2(0, y0 / tile), D2(len / tile, y0 / tile), D2(len / tile, y1 / tile), D2(0, y1 / tile)],
                    normal: n, mat: "", sector: sector, kind: "shell", back: nil)
}

/// A roof: `poly` ([x, z], the sector's own polygon) capped flat at height `y` (m).
struct ShellRoof { var poly: [D2]; var y: Double; var sector: String }

/// `planShell`'s result. The quads are in `wallQuads`' format with `mat` empty (the scene fills in the
/// sector's family) and `kind` "shell".
struct ShellPlan {
    var inner: [WallQuad] = []
    var quads: [WallQuad] = []
    var roofs: [ShellRoof] = []
    /// Interior sector id → the height its roof is capped at.
    var roofHeight: [String: Double] = [:]
}

/// The outside of the base as wall quads (wallQuads' format: corners a-bottom, b-bottom, b-top, a-top, normal
/// into the side it faces) and roof polygons:
///   inner   the parapets' and lowered walls' courtyard faces (they replace the cut walls in the level mesh);
///   quads   parapet outer faces and tops, interior façades (outward, from SHELL_BOTTOM to the roof) and the
///           steps between roofs of different height;
///   roofs   [{ poly, y, sector }]: each interior sector capped at its ceiling plus ROOF_THICK, or at the top of
///           the tallest open-sky wall it stands behind, so the blocks round the courtyard read as solid.
func planShell(_ level: Level, _ edges: OpenEdges? = nil) -> ShellPlan {
    let edges = edges ?? openEdges(level)
    var roof: [String: Double] = [:]
    var roofOrder: [String] = []
    for s in level.sectors where sectorClass(s) == "interior" { roof[s.id] = s.ceil + ROOF_THICK; roofOrder.append(s.id) }
    for w in level.walls {
        guard w.kind == "upper", let back = w.back, let r = roof[back], edges.loweredTop(w) == nil else { continue }
        if sectorClass(level.byId[w.front]!) != "interior" { roof[back] = max(r, w.top) }
    }
    // An open sector's wall that stays (a building stands just behind it) is that building's face: the
    // building is as tall as the wall, so the wall is never a free-standing fin seen from outside.
    for (w, b) in edges.backed { if let r = roof[b.id] { roof[b.id] = max(r, w.top) } }
    var plan = ShellPlan()
    for w in edges.parapets {
        let s = level.byId[w.front]!
        let top = s.floor + PARAPET
        plan.inner.append(shellQuad(w.a, w.b, s.floor, top, w.front))
        let n = outward(w)
        let ex = w.b[0] - w.a[0], ez = w.b[1] - w.a[1]
        var el = hypot(ex, ez)
        if el == 0 { el = 1 }
        // Outer face offset by the wall's thickness, run on past both ends by as much so corners close.
        let k = PARAPET_THICK / el
        let oa = D2(w.a[0] + n[0] * PARAPET_THICK - ex * k, w.a[1] + n[1] * PARAPET_THICK - ez * k)
        let ob = D2(w.b[0] + n[0] * PARAPET_THICK + ex * k, w.b[1] + n[1] * PARAPET_THICK + ez * k)
        plan.quads.append(shellQuad(ob, oa, SHELL_BOTTOM, top, w.front))
        // Top: a horizontal strip from the inner edge to the outer one, facing up.
        let ia = D2(w.a[0] - ex * k, w.a[1] - ez * k), ib = D2(w.b[0] + ex * k, w.b[1] + ez * k)
        plan.quads.append(WallQuad(
            corners: [D3(ia[0], top, ia[1]), D3(ib[0], top, ib[1]), D3(ob[0], top, ob[1]), D3(oa[0], top, oa[1])],
            uv: [D2(ia[0] / 2, ia[1] / 2), D2(ib[0] / 2, ib[1] / 2), D2(ob[0] / 2, ob[1] / 2), D2(oa[0] / 2, oa[1] / 2)],
            normal: D3(0, 1, 0), mat: "", sector: w.front, kind: "shell", back: nil))
    }
    for (w, top) in edges.lowered {
        plan.inner.append(shellQuad(w.a, w.b, w.kind == "upper" ? w.bottom : level.byId[w.front]!.floor, top, w.front))
    }
    for w in level.walls {
        guard w.back == nil, let r = roof[w.front] else { continue }
        plan.quads.append(shellQuad(w.b, w.a, SHELL_BOTTOM, r, w.front)) // reversed: faces out
    }
    // Steps between neighbouring roofs: every shared edge (the level's wall list only has edges whose heights differ).
    var owner: [PhobosEdgeKey: Sector] = [:]
    for s in level.sectors { for (i, p) in s.poly.enumerated() { owner[PhobosEdgeKey(p, s.poly[(i + 1) % s.poly.count], 1e3)] = s } }
    for s in level.sectors {
        guard let lo = roof[s.id] else { continue }
        for (i, a) in s.poly.enumerated() {
            let b = s.poly[(i + 1) % s.poly.count]
            guard let t = owner[PhobosEdgeKey(b, a, 1e3)], let hi = roof[t.id] else { continue }
            if hi - lo > 1e-6 { plan.quads.append(shellQuad(a, b, lo, hi, s.id)) } // faces into s, the lower roof
        }
    }
    plan.roofs = roofOrder.map { ShellRoof(poly: level.byId[$0]!.poly, y: roof[$0]!, sector: $0) }
    plan.roofHeight = roof
    return plan
}

// ---- terrain ----------------------------------------------------------------------------------------------

/// An axis-aligned box on the plan (m).
struct PlanBounds { var x0: Double, z0: Double, x1: Double, z1: Double }

private func planBounds(_ polys: [[D2]]) -> PlanBounds {
    var b = PlanBounds(x0: .infinity, z0: .infinity, x1: -.infinity, z1: -.infinity)
    for p in polys { for q in p { b.x0 = min(b.x0, q[0]); b.z0 = min(b.z0, q[1]); b.x1 = max(b.x1, q[0]); b.z1 = max(b.z1, q[1]) } }
    return b
}

/// Seeded 2D value noise with smooth interpolation, in [-1, 1].
private struct ValueNoise {
    let seed: Int32

    @inline(__always) private func h(_ i: Int32, _ j: Int32) -> Double {
        var t = (i &* 374_761_393) &+ (j &* 668_265_263) &+ seed
        t = (t ^ Int32(bitPattern: UInt32(bitPattern: t) >> 13)) &* 1_274_126_177
        return (Double(UInt32(bitPattern: t) ^ (UInt32(bitPattern: t) >> 16)) / 4_294_967_296) * 2 - 1
    }

    @inline(__always) func callAsFunction(_ x: Double, _ z: Double) -> Double {
        let fi = x.rounded(.down), fj = z.rounded(.down), fx = x - fi, fz = z - fj
        let i = Int32(truncatingIfNeeded: Int(fi)), j = Int32(truncatingIfNeeded: Int(fj))
        let u = fx * fx * (3 - 2 * fx), v = fz * fz * (3 - 2 * fz)
        let a = h(i, j), b = h(i &+ 1, j), c = h(i, j &+ 1), d = h(i &+ 1, j &+ 1)
        return a + (b - a) * u + (c - a) * v + (a - b - c + d) * u * v
    }
}

/// Bowl, raised rim and ejecta falloff: height at s = distance / radius.
private func craterProfile(_ s: Double, _ depth: Double, _ rim: Double) -> Double {
    if s < 1 { return rim - depth * (1 - s * s) * (1 - 0.35 * s * s) }
    return rim * pow(s, -3) * (1 - smooth(2.2, 3, s))
}

/// ground.bin decoded: `n` x `n` heights in metres, row-major, on `step` m posts; `size` = n x step (m).
struct GroundData {
    let n: Int
    let step: Double
    let size: Double
    let h: [Float]
}

/// ground.bin (little-endian int16 centimetres) as heights in metres. nil if the size is wrong.
func decodeGround(_ buffer: Data, _ n: Int = GROUND_N, _ step: Double = GROUND_STEP) -> GroundData? {
    guard buffer.count / 2 == n * n else { return nil }
    var h = [Float](repeating: 0, count: n * n)
    buffer.withUnsafeBytes { raw in
        for i in 0..<(n * n) { h[i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 100 }
    }
    return GroundData(n: n, step: step, size: Double(n) * step, h: h)
}

/// The real ground placed on the world: centred on `center`, turned by `angle`. uv(x, z) gives the scan's
/// coordinates (u along a row, v down the rows, 0..1; the same frame as ground-albedo and ground-normal),
/// height(x, z) the scan's height there (bilinear; clamped at the square's edge).
final class GroundPlacement {
    let g: GroundData
    let angle: Double
    let cos: Double
    let sin: Double
    let center: D2
    let size: Double

    init(_ g: GroundData, _ center: D2, _ angle: Double) {
        self.g = g; self.center = center; self.angle = angle
        cos = Foundation.cos(angle); sin = Foundation.sin(angle); size = g.size
    }

    @inline(__always) func uv(_ x: Double, _ z: Double) -> (u: Double, v: Double) {
        let dx = x - center[0], dz = z - center[1]
        return ((cos * dx + sin * dz) / size + 0.5, (-sin * dx + cos * dz) / size + 0.5)
    }

    func height(_ x: Double, _ z: Double) -> Double {
        let (u, v) = uv(x, z)
        let n = g.n, nd = Double(n)
        let fx = min(nd - 1, max(0, u * nd - 0.5)), fz = min(nd - 1, max(0, v * nd - 0.5))
        let i = min(n - 2, Int(fx)), j = min(n - 2, Int(fz))
        let tx = fx - Double(i), tz = fz - Double(j), k = j * n + i
        return g.h.withUnsafeBufferPointer { h in
            let a = Double(h[k]) + (Double(h[k + 1]) - Double(h[k])) * tx
            let b = Double(h[k + n]) + (Double(h[k + n + 1]) - Double(h[k + n])) * tx
            return a + (b - a) * tz
        }
    }
}

struct Crater { var x: Double, z: Double, R: Double, depth: Double, rim: Double, fresh: Double }
struct Groove { var dx: Double, dz: Double, off: Double, w: Double, depth: Double, phase: Double, pit: Double }
/// `Terrain.sample`: the ground without the scan, the scan's height there, and the weight it carries
/// (height = base + scan x weight).
struct TerrainSample { var base: Double, scan: Double, weight: Double }

/// The ground outside, for one seed (`makeTerrain`). `footprint` is the sectors where the terrain must not
/// show (interior and courtyard sectors, and any open sector whose floor is a slime pool); `exteriors` are
/// the open sectors whose floor the terrain itself becomes. `ground` is the real ground's placement, or nil.
final class Terrain {
    let center: D2
    let halfDiag: Double
    let footprint: [Sector]
    let exteriors: [Sector]
    private(set) var craters: [Crater] = []
    private(set) var grooves: [Groove] = []
    let bounds: PlanBounds
    private(set) var ground: GroundPlacement?

    private let fpBounds: [PlanBounds]
    private let exBounds: [PlanBounds]
    private let marsAz: Double
    private var n1 = ValueNoise(seed: 0)
    private var n2 = ValueNoise(seed: 0)

    fileprivate init(_ level: Level, _ rng: Rng, _ marsFlat: D2, _ realGround: GroundData?) {
        var footprint: [Sector] = [], exteriors: [Sector] = []
        for s in level.sectors {
            if sectorClass(s) == "exterior" && !s.has("slime") { exteriors.append(s) } else { footprint.append(s) }
        }
        self.footprint = footprint; self.exteriors = exteriors
        let all = planBounds(level.sectors.map { $0.poly })
        bounds = all
        center = D2((all.x0 + all.x1) / 2, (all.z0 + all.z1) / 2)
        halfDiag = hypot(all.x1 - all.x0, all.z1 - all.z0) / 2
        fpBounds = footprint.map { planBounds([$0.poly]) }
        exBounds = exteriors.map { planBounds([$0.poly]) }
        marsAz = atan2(marsFlat[1], marsFlat[0])

        // Craters: a few big ones far out to the sides, a power law of smaller ones everywhere, none on the base.
        func place(_ rMin: Double, _ rMax: Double, _ distMin: Double, _ distMax: Double, _ n: Int, _ side: Bool) {
            var k = 0, tries = 0
            while k < n && tries < n * 30 {
                defer { tries += 1 }
                let u = rng.next()
                let R = rMin * pow(rMax / rMin, u * u) // more small than big
                let az = side ? marsAz + (rng.next() < 0.5 ? 1 : -1) * rng.range(55, 150) * DEG : rng.range(0, 2 * Double.pi)
                let d = rng.range(distMin * distMin, distMax * distMax).squareRoot()
                let x = center[0] + cos(az) * d, z = center[1] + sin(az) * d
                if footprintDistance(x, z) < R * 2.4 + 6 { continue }
                if exteriors.indices.contains(where: { polyDist(exteriors[$0], exBounds[$0], x, z) < R * 2.4 + 4 }) { continue }
                let fresh = rng.next()
                // (the JavaScript's object literal draws depth, then rim)
                let depth = R * rng.range(0.14, 0.22), rim = R * rng.range(0.03, 0.05)
                craters.append(Crater(x: x, z: z, R: R, depth: depth, rim: rim, fresh: fresh))
                k += 1
            }
        }
        // The real ground brings its own craters.
        if realGround == nil {
            place(250, 650, 900, 1600, 4, true)
            place(30, 140, 200, 1500, 40, false)
            place(14, 40, 50, 300, 10, false)
            place(6, 40, 30, 600, 70, false)
            place(1.2, 8, 6, 300, 160, false)
        }

        // Grooves: one family of near-parallel troughs with pit chains along them, kept off the base.
        let gAz = rng.range(0, Double.pi)
        for _ in 0..<4 {
            let az = gAz + rng.range(-6, 6) * DEG
            let off = (rng.next() < 0.5 ? -1.0 : 1.0) * rng.range(140, 900)
            let w = rng.range(10, 26), depth = rng.range(3, 8), phase = rng.range(0, 100), pit = rng.range(35, 70)
            grooves.append(Groove(dx: cos(az), dz: sin(az), off: off, w: w, depth: depth, phase: phase, pit: pit))
        }

        n1 = ValueNoise(seed: Int32(rng.next() * 2_147_483_648))
        n2 = ValueNoise(seed: Int32(rng.next() * 2_147_483_648))
        if let realGround { ground = GroundPlacement(realGround, center, rng.range(0, Double.pi * 2)) }
    }

    private func polyDist(_ s: Sector, _ b: PlanBounds, _ x: Double, _ z: Double) -> Double {
        if x >= b.x0 && x <= b.x1 && z >= b.z0 && z <= b.z1 && insidePoly(s.poly, x, z) { return 0 }
        // Cheap lower bound first: the box distance.
        return edgeDistance(s.poly, x, z)
    }

    /// Distance (m) from (x, z) to the base's footprint; 0 inside it. Far out (beyond halfDiag + 60 m from the
    /// centre) it is only a bound: r - halfDiag.
    func footprintDistance(_ x: Double, _ z: Double) -> Double {
        let r = hypot(x - center[0], z - center[1])
        if r > halfDiag + 60 { return r - halfDiag } // far out: a bound is all anyone needs
        var d = Double.infinity
        for i in footprint.indices {
            let b = fpBounds[i]
            let bx = max(b.x0 - x, 0, x - b.x1), bz = max(b.z0 - z, 0, z - b.z1)
            if hypot(bx, bz) >= d { continue }
            d = min(d, polyDist(footprint[i], b, x, z))
            if d == 0 { return 0 }
        }
        return d
    }

    func inFootprint(_ x: Double, _ z: Double) -> Bool {
        for i in footprint.indices {
            let b = fpBounds[i]
            if x >= b.x0 && x <= b.x1 && z >= b.z0 && z <= b.z1 && insidePoly(footprint[i].poly, x, z) { return true }
        }
        return false
    }

    // Relief that grows with distance (rough, but never a cliff), and broad ridges far out. The real ground
    // replaces the made-up near and mid relief (it is added in `natural`, so it can be weighed apart).
    private func relief(_ x: Double, _ z: Double, _ r: Double) -> Double {
        var near = 0.0, mid = 0.0
        if ground == nil {
            near = 0.05 * n1(x / 3 + 17.3, z / 3 - 9.1) + 0.18 * n2(x / 9 + 17.3, z / 9 - 9.1)
                + 0.55 * n1(x / 23 + 17.3, z / 23 - 9.1) + 1.6 * n2(x / 60 + 17.3, z / 60 - 9.1)
            mid = (3 * n1(x / 160 + 17.3, z / 160 - 9.1) + 7 * n2(x / 420 + 17.3, z / 420 - 9.1)) * (0.6 + smooth(80, 700, r))
        }
        let ridgeN = 1 - abs(n2(x / 700 + 3.1, z / 700 + 7.7))
        let ang = atan2(z - center[1], x - center[0]) - marsAz
        let towardMars = max(0, cos(ang))
        let ridge = ridgeN * ridgeN * 170 * smooth(450, 1250, r) * (1 - smooth(1650, 1930, r)) * (1 - 0.8 * towardMars * towardMars)
        return near + mid + ridge
    }

    private func craterHeight(_ x: Double, _ z: Double) -> Double {
        var h = 0.0
        for c in craters {
            let dx = x - c.x, dz = z - c.z
            let s2 = (dx * dx + dz * dz) / (c.R * c.R)
            if s2 >= 9 { continue }
            h += craterProfile(s2.squareRoot(), c.depth, c.rim)
        }
        return h
    }

    private func grooveHeight(_ x: Double, _ z: Double) -> Double {
        var h = 0.0
        for g in grooves {
            let across = (x - center[0]) * -g.dz + (z - center[1]) * g.dx - g.off
            let along = (x - center[0]) * g.dx + (z - center[1]) * g.dz
            let q = across / g.w
            if abs(q) > 3.5 { continue }
            let pits = 0.65 + 0.35 * cos((along / g.pit + g.phase) * 2 * Double.pi)
            let e = abs(q) - 1.6
            h += -g.depth * pits * exp(-q * q) + 0.12 * g.depth * exp(-(e * e) * 2)
        }
        return h
    }

    /// One evaluation of everything at a point: the ground without the scan (base), the scan's height there and
    /// the weight it carries (the pad's keep times the exterior basin's ramp, tapered before the mesh ends).
    func sample(_ x: Double, _ z: Double) -> TerrainSample {
        var ramp = 1.0, floor = 0.0
        for i in exteriors.indices {
            let s = exteriors[i]
            let d = polyDist(s, exBounds[i], x, z)
            if d == 0 { return TerrainSample(base: s.floor, scan: 0, weight: 0) }
            let t = smooth(0, 25, d)
            if t < ramp { ramp = t; floor = s.floor }
        }
        let r = hypot(x - center[0], z - center[1])
        let keep = smooth(1, 22, footprintDistance(x, z)) // flat pad by the walls, full relief 22 m out
        // The sphere's drop is measured from the base centre (under 0.2 m anywhere on the base).
        let nat = PAD + (relief(x, z, r) + craterHeight(x, z) + grooveHeight(x, z)) * keep - curvatureDrop(r)
        let base = ramp < 1 ? floor + (nat - floor) * ramp : nat
        guard let ground else { return TerrainSample(base: base, scan: 0, weight: 0) }
        return TerrainSample(base: base, scan: ground.height(x, z), weight: keep * ramp * (1 - smooth(1650, 1930, r)))
    }

    /// The ground's height (m, world y) at (x, z).
    func height(_ x: Double, _ z: Double) -> Double { let e = sample(x, z); return e.base + e.scan * e.weight }
    func baseHeight(_ x: Double, _ z: Double) -> Double { sample(x, z).base }
    func reliefWeight(_ x: Double, _ z: Double) -> Double { sample(x, z).weight }

    /// Albedo multiplier: fresh craters and their ejecta are bright, groove floors and old crater bowls darker,
    /// and broad patches of lighter and darker dust.
    func shade(_ x: Double, _ z: Double) -> Double {
        if ground != nil { return 1 } // the real ground's albedo is its photograph (Sky.swift)
        var k = 1 + 0.12 * n1(x / 90 - 4.2, z / 90 + 1.3) + 0.06 * n2(x / 23, z / 23)
        for c in craters {
            let dx = x - c.x, dz = z - c.z
            let s = (dx * dx + dz * dz).squareRoot() / c.R
            if s >= 3 { continue }
            let fresh = c.fresh > 0.7 ? 0.35 : 0.08
            k += s < 1 ? -0.08 * (1 - s * s) : fresh * exp(-(s - 1) * 1.6)
        }
        for g in grooves {
            let across = ((x - center[0]) * -g.dz + (z - center[1]) * g.dx - g.off) / g.w
            if abs(across) < 3 { k -= 0.1 * exp(-across * across) }
        }
        return min(1.6, max(0.55, k))
    }
}

/// The ground outside, for this seed (see `Terrain`). `realGround` (decodeGround) replaces the made-up
/// craters and fBm with measured heights.
func makeTerrain(_ level: Level, _ rng: Rng, _ marsFlat: D2 = D2(0, 1), _ realGround: GroundData? = nil) -> Terrain {
    Terrain(level, rng, marsFlat, realGround)
}

/// One boulder (`scatterBoulders`): position (m; y already sunk a fifth of `size` into the ground), `size`
/// (m), `yaw` / `tiltX` / `tiltZ` (radians), `model` "a", "b" or "lo", and whether it lies in the sun's
/// shadow box.
struct Boulder {
    var x: Double, y: Double, z: Double
    var size: Double
    var yaw: Double, tiltX: Double, tiltZ: Double
    var near: Bool
    var model: String
}

/// Boulders for this seed: model 'a' (the finer of the two code-built shapes, some big near rocks), 'b' (the
/// other near rocks) or 'lo' (a stand-in lump, far rocks). Sizes on a power law (most knee-high, a few the
/// height of a person, the odd house-sized one far out); every one is sunk by a fifth of its size so it sits
/// in the ground. `near` ones lie inside the sun's shadow box `box`; the rest get projected shadows.
func scatterBoulders(_ terrain: Terrain, _ rng: Rng, _ box: PlanBounds, near nearCount: Int = 130, far farCount: Int = 260) -> [Boulder] {
    var out: [Boulder] = []
    func add(_ x: Double, _ z: Double, _ size: Double) {
        let y = terrain.height(x, z) - size * 0.2
        let near = x >= box.x0 && x <= box.x1 && z >= box.z0 && z <= box.z1
        let yaw = rng.range(0, Double.pi * 2), tiltX = rng.range(-0.25, 0.25), tiltZ = rng.range(-0.25, 0.25)
        let model = near ? (size > 1.6 && rng.next() < 0.5 ? "a" : "b") : "lo"
        out.append(Boulder(x: x, y: y, z: z, size: size, yaw: yaw, tiltX: tiltX, tiltZ: tiltZ, near: near, model: model))
    }
    let cx = terrain.center[0], cz = terrain.center[1]
    // Near: inside the shadow box, off the base and clear of the walls (a boulder against a wall is a clipping risk).
    var k = 0, tries = 0
    while k < nearCount && tries < nearCount * 50 {
        tries += 1
        let x = rng.range(box.x0, box.x1), z = rng.range(box.z0, box.z1)
        let u = rng.next()
        let size = 0.25 * pow(10, u * u * 1.0) // 0.25 .. 2.5 m
        if terrain.footprintDistance(x, z) < 1.5 + size { continue }
        add(x, z, size)
        k += 1
    }
    // Far: out to 600 m, thinning with distance; bigger ones further out where only they would show.
    k = 0; tries = 0
    while k < farCount && tries < farCount * 50 {
        tries += 1
        let az = rng.range(0, Double.pi * 2), d = terrain.halfDiag + 30 + pow(rng.next(), 1.6) * 560
        let x = cx + cos(az) * d, z = cz + sin(az) * d
        if x >= box.x0 && x <= box.x1 && z >= box.z0 && z <= box.z1 { continue }
        let u = rng.next()
        let size = min(9, (0.5 + d / 250) * pow(10, u * u * u * 0.8))
        add(x, z, size)
        k += 1
    }
    return out
}

// ---- the real sky ----
// Stars and the Milky Way come in the ICRS frame (x toward RA 0, z toward the north celestial pole).
// skyOrientation turns that frame onto the world so the galactic centre, the brightest stretch of the band,
// hangs MILKY_WAY.fromMars degrees of azimuth to the side of Mars away from the sun, MILKY_WAY.elevation up,
// with the band climbing steeply (MILKY_WAY.tilt from the horizontal) away from Mars: in the courtyard and
// computer-room views Mars and the galaxy share the frame, and the sun's glare stays on the other side.
private func radec(_ ra: Double, _ dec: Double) -> D3 { D3(cos(dec * DEG) * cos(ra * DEG), cos(dec * DEG) * sin(ra * DEG), sin(dec * DEG)) }
let GALACTIC_CENTER = radec(266.405, -28.936) // Sgr A*
let GALACTIC_POLE = radec(192.8595, 27.1283) // north galactic pole
enum MILKY_WAY { // degrees
    static let fromMars = 50.0
    static let elevation = 22.0
    static let tilt = 62.0
}

private func norm3(_ a: D3) -> D3 { let l = hypot3(a[0], a[1], a[2]); return a / (l == 0 ? 1 : l) }

/// The rotation (row-major 3x3, nine numbers) taking ICRS directions to world directions (see above).
func skyOrientation(_ marsDir: D3, _ sunDir: D3, fromMars: Double = MILKY_WAY.fromMars, elevation: Double = MILKY_WAY.elevation,
                    tilt: Double = MILKY_WAY.tilt) -> [Double] {
    func az(_ v: D3) -> Double { atan2(v[2], v[0]) }
    let mAz = az(marsDir)
    let sn = sin(az(sunDir) - mAz)
    let side: Double = sn > 0 ? 1 : (sn < 0 ? -1 : 1)
    let a = mAz - side * fromMars * DEG, e = elevation * DEG
    let wc = D3(cos(e) * cos(a), sin(e), cos(e) * sin(a))
    let up = D3(0, 1, 0)
    let upPerp = norm3(up + (-simd_dot(up, wc)) * wc)
    var h = norm3(simd_cross(up, wc))
    if h[0] * marsDir[0] + h[2] * marsDir[2] > 0 { h = -h } // away from Mars
    let t = h * cos(tilt * DEG) + sin(tilt * DEG) * upPerp
    let wn = norm3(simd_cross(wc, t))
    let gc = GALACTIC_CENTER
    let gn = norm3(GALACTIC_POLE + (-simd_dot(GALACTIC_POLE, gc)) * gc)
    let W = [wc, wn, simd_cross(wc, wn)], G = [gc, gn, simd_cross(gc, gn)]
    var Q = [Double](repeating: 0, count: 9)
    for k in 0..<3 { for i in 0..<3 { for j in 0..<3 { Q[i * 3 + j] += W[k][i] * G[k][j] } } }
    return Q
}

/// Q (row-major 3x3) applied to a direction.
func applySky(_ Q: [Double], _ d: D3) -> D3 {
    D3(Q[0] * d[0] + Q[1] * d[1] + Q[2] * d[2], Q[3] * d[0] + Q[4] * d[1] + Q[5] * d[2], Q[6] * d[0] + Q[7] * d[1] + Q[8] * d[2])
}

/// stars.bin decoded: `dir` 3 floats a star (ICRS unit vectors), `mag` (V), `color` 3 floats a star (rgb 0..1).
struct StarCatalogue {
    let count: Int
    let dir: [Float]
    let mag: [Float]
    let color: [Float]
}

/// stars.bin (tools/prepare-sky-ground.py: the Hipparcos catalogue, brightest first, 10 bytes a star).
func decodeStars(_ buffer: Data) -> StarCatalogue {
    let count = buffer.count / 10
    var dir = [Float](repeating: 0, count: count * 3), mag = [Float](repeating: 0, count: count), color = [Float](repeating: 0, count: count * 3)
    buffer.withUnsafeBytes { raw in
        for i in 0..<count {
            let o = i * 10
            let x = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o, as: Int16.self)))
            let y = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o + 2, as: Int16.self)))
            let z = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o + 4, as: Int16.self)))
            var l = hypot3(x, y, z)
            if l == 0 { l = 1 }
            dir[i * 3] = Float(x / l); dir[i * 3 + 1] = Float(y / l); dir[i * 3 + 2] = Float(z / l)
            mag[i] = Float(Double(raw[o + 6]) / 16 - 2)
            for c in 0..<3 { color[i * 3 + c] = Float(Double(raw[o + 7 + c]) / 255) }
        }
    }
    return StarCatalogue(count: count, dir: dir, mag: mag, color: color)
}
