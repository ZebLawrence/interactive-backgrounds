import Foundation

// Hangar — Scatter: where the seeded dressing goes. Pure: no Metal (Props.swift builds the meshes). As the web
// version's scatter.js.
//
// scatterProps(level, graph, rng, catalogue, avoid) puts the floor props of `catalogue` in every walkable room
// (not slime, the walkway, a door, the lift, a sill or a corridor) by four rules:
//   wall     backed onto a solid wall (WALL_GAP at most between them) and turned to face away from it
//   corner   in a concave right-angle corner, backed onto one wall with a side onto the other
//   cluster  groups of 2 to 5 touching (gaps under 2 cm), never overlapping, anchored on a wall, a corner or free
//   free     anywhere on the room's floor at any heading
// `perRoom: [min, max]` is how many of an entry a room of 100 m² gets (clusters: how many groups), scaled with
// the room's area (half for a small room, up to 2.5 times for the computer rooms). An entry with `mount`
// hangs on its wall that high above the floor (wall boxes). Nothing comes within NAV_CLEAR of a nav-graph edge
// the walker uses (every edge on a shortest route between two pois or the start), nothing overlaps anything
// else, and nothing crowds the door frames, wall switches, consoles or the pois (PropPlan.swift); `avoid`
// adds circles to keep off ({ x, z, r }: the wet patches). Output: [PropPlacement]: (x, z) is the footprint's
// centre, yaw turns the model's +z (its front) to face the room, w × d is the scaled footprint (w along the
// model's x), `spin` turns a round model about its own axis without changing the footprint, `gap` (wall and
// corner items) is how far the back stands off its wall: FLUSH_GAP for mounted boxes and `flush` entries (the
// scrap's plate leans on the wall), 1 to 3.5 cm for the rest.
//
// The walker treats the props as walls: propObstacles(placements).distance(x, z) is the distance to the
// nearest footprint (negative inside one) and blockNav(graph, obstacles) drops the nav nodes and edges they
// stand on, so a click can never send the camera through a drum.
//
// planPipes(level, rng): pipe runs along walls above head height with brackets (Ruling R15).
// planDecals(level, rng): grime along wall bases, darkened room corners and leak streaks down the walls.
// Units: metres, x east, z south; yaw as three.js rotation.y.

let NAV_CLEAR = 0.6 // m from any used nav edge
let WALL_GAP = 0.05 // m at most between a wall item's back and its wall
let FLUSH_GAP = 0.001 // m: wall-mounted items and those that lean on the wall (`flush`) sit this close
private let ITEM_GAP = 0.2 // m between props that are not in one cluster
private let TOUCH = (0.003, 0.015) // m between neighbours in a cluster
private let DOOR_KEEP = 0.5 // m beyond a door's half width
private let SWITCH_KEEP = 0.45
private let CONSOLE_KEEP = 0.35
private let POI_KEEP = 0.9
private let MIN_ROOM = 8.0 // m²
private let TRIES = 40
private let NO_PROPS = ["slime", "walkway", "door", "lift", "window", "corridor", "sky"]
private let ORDER = ["corner": 0, "wall": 1, "cluster": 2, "free": 3]

/// One kind of floor prop. `footprint` is the model's measured bounding box (w along the model's x, d along
/// its z, its front); `rule` "wall", "corner", "cluster" or "free"; `perRoom` (min, max) per 100 m² of room.
struct CatalogueEntry {
    var name: String
    var footprint: D2
    var rule: String
    var perRoom: (Int, Int)
    /// Leans on its wall (FLUSH_GAP off it).
    var flush = false
    /// Hangs on its wall this high above the floor (m), or nil for a floor prop.
    var mount: Double? = nil
    /// Round about its own axis: gets a random `spin`.
    var round = false
    /// Scale varies ±6 %.
    var vary = false
}

// Props from the manifest (Poly Haven, CC0: the power box and the two drums) and built in Props.swift (reel,
// scrap, junction box). Footprints are the models' measured bounding boxes (w along the model's x, d along its
// z, its front).
let CATALOGUE: [CatalogueEntry] = [
    CatalogueEntry(name: "scrap", footprint: D2(0.62, 0.5), rule: "corner", perRoom: (0, 1), flush: true), // a plate leans on the wall
    CatalogueEntry(name: "power-box", footprint: D2(0.35, 0.1), rule: "wall", perRoom: (0, 1), mount: 1.15), // the panel without its door
    CatalogueEntry(name: "junction-box", footprint: D2(0.34, 0.14), rule: "wall", perRoom: (1, 2), mount: 1.45),
    CatalogueEntry(name: "drum-red", footprint: D2(0.57, 0.57), rule: "cluster", perRoom: (0, 1), round: true, vary: true),
    CatalogueEntry(name: "drum-blue", footprint: D2(0.49, 0.49), rule: "cluster", perRoom: (0, 1), round: true, vary: true),
    CatalogueEntry(name: "cable-reel", footprint: D2(0.72, 0.46), rule: "free", perRoom: (0, 1)),
]

/// One placed prop (see the header). A class: a cluster's anchor loses its `side` and `gap` after it is made.
final class PropPlacement {
    var name: String
    /// "wall", "corner", "cluster" or "free".
    var rule: String
    var sector: String
    /// The sector's floor (m).
    var floor: Double
    /// The footprint's centre; y = floor + mount.
    var x: Double, y: Double, z: Double
    var yaw: Double
    var scale: Double
    /// The scaled footprint: w along the model's x, d along its z.
    var w: Double, d: Double
    var spin: Double
    var mount: Double?
    /// Corner items: which local x side (±1) faces the side wall.
    var side: Double?
    /// Wall and corner items: how far the back stands off its wall (m).
    var gap: Double?
    /// Cluster members: the cluster's number.
    var group: Int?

    init(name: String, rule: String, sector: String, floor: Double, x: Double, y: Double, z: Double, yaw: Double, scale: Double,
         w: Double, d: Double, spin: Double, mount: Double? = nil, side: Double? = nil, gap: Double? = nil, group: Int? = nil) {
        self.name = name; self.rule = rule; self.sector = sector; self.floor = floor; self.x = x; self.y = y; self.z = z
        self.yaw = yaw; self.scale = scale; self.w = w; self.d = d; self.spin = spin
        self.mount = mount; self.side = side; self.gap = gap; self.group = group
    }
}

// ---------------------------------------------------------------------------------------------
// Geometry: oriented footprints. Local x = (cos yaw, -sin yaw), local z (the front) = (sin yaw, cos yaw).

/// An oriented rectangle on the plan: centre (x, z), local x axis (ax, az), local z axis (bx, bz), half
/// width and depth, its four corners (back-left, back-right, front-right, front-left), the back edge's two
/// ends, the middle of the side facing the side wall (corner items), and its bounding box.
struct Footprint {
    var x: Double, z: Double
    var ax: Double, az: Double, bx: Double, bz: Double
    var hw: Double, hd: Double
    var corners: [D2] = []
    var back: [D2] = []
    var side: D2? = nil
    var box = (x0: Double.infinity, x1: -Double.infinity, z0: Double.infinity, z1: -Double.infinity)

    /// The point `u` along local x and `v` along local z from the centre.
    func at(_ u: Double, _ v: Double) -> D2 { D2(x + ax * u + bx * v, z + az * u + bz * v) }
}

/// The footprint of a placement-like { x, z, yaw, w, d, side? }.
func footprint(x: Double, z: Double, yaw: Double, w: Double, d: Double, side: Double? = nil) -> Footprint {
    let c = cos(yaw), s = sin(yaw)
    var f = Footprint(x: x, z: z, ax: c, az: -s, bx: s, bz: c, hw: w / 2, hd: d / 2)
    f.corners = [f.at(-f.hw, -f.hd), f.at(f.hw, -f.hd), f.at(f.hw, f.hd), f.at(-f.hw, f.hd)]
    f.back = [f.corners[0], f.corners[1]]
    if let side, side != 0 { f.side = f.at(side * f.hw, 0) }
    for p in f.corners { f.box.x0 = min(f.box.x0, p[0]); f.box.x1 = max(f.box.x1, p[0]); f.box.z0 = min(f.box.z0, p[1]); f.box.z1 = max(f.box.z1, p[1]) }
    return f
}

func footprint(_ p: PropPlacement) -> Footprint { footprint(x: p.x, z: p.z, yaw: p.yaw, w: p.w, d: p.d, side: p.side) }

@inline(__always) private func local(_ f: Footprint, _ x: Double, _ z: Double) -> (Double, Double) {
    let dx = x - f.x, dz = z - f.z
    return (dx * f.ax + dz * f.az, dx * f.bx + dz * f.bz)
}

/// Distance from (x, z) to footprint f; negative inside (minus the depth to its nearest side).
func pointRectDistance(_ f: Footprint, _ x: Double, _ z: Double) -> Double {
    let (u, v) = local(f, x, z)
    let du = abs(u) - f.hw, dv = abs(v) - f.hd
    if du <= 0 && dv <= 0 { return max(du, dv) }
    return hypot(max(du, 0), max(dv, 0))
}

private func segPoint(_ ax: Double, _ az: Double, _ bx: Double, _ bz: Double, _ x: Double, _ z: Double) -> Double {
    let ex = bx - ax, ez = bz - az, l2 = ex * ex + ez * ez
    let t = l2 > 0 ? max(0, min(1, ((x - ax) * ex + (z - az) * ez) / l2)) : 0
    return hypot(ax + ex * t - x, az + ez * t - z)
}

/// Distance from segment a-b to footprint f (0 if it touches or crosses it).
func segRectDistance(_ f: Footprint, _ a: D2, _ b: D2) -> Double {
    let (ua, va) = local(f, a[0], a[1]), (ub, vb) = local(f, b[0], b[1])
    // Liang-Barsky clip against the box: any part inside means 0.
    var t0 = 0.0, t1 = 1.0
    let du = ub - ua, dv = vb - va
    func clip(_ p: Double, _ q: Double) -> Bool {
        if abs(p) < 1e-12 { return q >= 0 }
        let r = q / p
        if p < 0 { if r > t1 { return false }; if r > t0 { t0 = r } } else { if r < t0 { return false }; if r < t1 { t1 = r } }
        return true
    }
    if clip(-du, ua + f.hw) && clip(du, f.hw - ua) && clip(-dv, va + f.hd) && clip(dv, f.hd - va) && t0 <= t1 { return 0 }
    var d = min(pointRectDistance(f, a[0], a[1]), pointRectDistance(f, b[0], b[1]))
    for c in f.corners { d = min(d, segPoint(a[0], a[1], b[0], b[1], c[0], c[1])) }
    return d
}

/// Signed gap between two footprints along the best separating axis (negative: they overlap by that much).
func rectGap(_ f: Footprint, _ g: Footprint) -> Double {
    var best = -Double.infinity
    for (nx, nz) in [(f.ax, f.az), (f.bx, f.bz), (g.ax, g.az), (g.bx, g.bz)] {
        var fa = Double.infinity, fb = -Double.infinity, ga = Double.infinity, gb = -Double.infinity
        for c in f.corners { let p = c[0] * nx + c[1] * nz; fa = min(fa, p); fb = max(fb, p) }
        for c in g.corners { let p = c[0] * nx + c[1] * nz; ga = min(ga, p); gb = max(gb, p) }
        best = max(best, ga - fb, fa - gb)
    }
    if best <= 0 { return best }
    // Separated: the true distance (corners to edges), which is at least the axis gap.
    var d = Double.infinity
    for i in 0..<4 {
        let a = f.corners[i], b = f.corners[(i + 1) % 4]
        for p in g.corners { d = min(d, segPoint(a[0], a[1], b[0], b[1], p[0], p[1])) }
        let c = g.corners[i], e = g.corners[(i + 1) % 4]
        for p in f.corners { d = min(d, segPoint(c[0], c[1], e[0], e[1], p[0], p[1])) }
    }
    return d
}

/// Distance from (x, z) to the nearest solid wall of sector `sectorId`.
func wallDistance(_ level: Level, _ sectorId: String, _ x: Double, _ z: Double) -> Double {
    var d = Double.infinity
    for w in level.walls where w.kind == "solid" && w.front == sectorId { d = min(d, segPoint(w.a[0], w.a[1], w.b[0], w.b[1], x, z)) }
    return d
}

// ---------------------------------------------------------------------------------------------
// The routes the walker takes.

/// What the JavaScript keeps in WeakMaps keyed on the graph: a few entries, dropped with their graph.
private final class GraphCache<T> {
    private var entries: [(graph: () -> NavGraph?, value: T)] = []
    private let lock = NSLock()

    func get(_ graph: NavGraph) -> T? {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll { $0.graph() == nil }
        return entries.first { $0.graph() === graph }?.value
    }

    func set(_ graph: NavGraph, _ value: T) {
        lock.lock(); defer { lock.unlock() }
        entries.append(({ [weak graph] in graph }, value))
    }
}

nonisolated(unsafe) private let usedCache = GraphCache<[(D2, D2)]>()

/// Segments (a, b) of every nav edge on a shortest route between two pois (or the start).
func usedEdges(_ level: Level, _ graph: NavGraph) -> [(D2, D2)] {
    if let c = usedCache.get(graph) { return c }
    // Largest connected component.
    var comp = [Int](repeating: -1, count: graph.nodes.count)
    var main = -1, mainSize = 0
    for n in graph.nodes {
        if comp[n.id] >= 0 { continue }
        let c = n.id
        var stack = [n.id]
        comp[n.id] = c
        var size = 0
        while let id = stack.popLast() {
            size += 1
            for e in graph.edges[id] ?? [] where comp[e.to] < 0 { comp[e.to] = c; stack.append(e.to) }
        }
        if size > mainSize { mainSize = size; main = c }
    }
    func nearestIn(_ x: Double, _ z: Double, _ sector: String?) -> Int? {
        var best: Int? = nil, bd = Double.infinity
        for n in graph.nodes {
            if comp[n.id] != main || (sector != nil && n.sector != sector) { continue }
            let d = hypot(n.x - x, n.z - z)
            if d < bd { bd = d; best = n.id }
        }
        return best
    }
    var ends: [Int] = [] // a Set in insertion order
    for p in level.pois {
        let own = level.sectors.first { insidePoly($0.poly, p.x, p.z) }
        if let id = nearestIn(p.x, p.z, own?.id) ?? nearestIn(p.x, p.z, nil), !ends.contains(id) { ends.append(id) }
    }
    if let st = nearestIn(level.start.x, level.start.z, nil), !ends.contains(st) { ends.append(st) }
    let list = ends
    var seen = Set<Int>(), out: [(D2, D2)] = []
    for i in list.indices {
        for j in (i + 1)..<max(i + 1, list.count) {
            guard let path = findPath(graph, list[i], list[j]) else { continue }
            var k = 0
            while k + 1 < path.count {
                let a = min(path[k], path[k + 1]), b = max(path[k], path[k + 1])
                k += 1
                let key = a * 1_000_000 + b
                if seen.contains(key) { continue }
                seen.insert(key)
                let A = graph.nodes[a], B = graph.nodes[b]
                out.append((D2(A.x, A.z), D2(B.x, B.z)))
            }
        }
    }
    usedCache.set(graph, out)
    return out
}

@inline(__always) private func cellOf(_ v: Double, _ cell: Double) -> Int { Int((v / cell).rounded(.down)) }

/// A bucketed segment index: min distance from a footprint to any segment, looked at within `reach`.
private final class SegIndex {
    private let segs: [(D2, D2)]
    private var cells: [Int: [Int]] = [:]
    private let cell: Double

    init(_ segs: [(D2, D2)], _ reach: Double, _ cell: Double = 2) {
        self.segs = segs; self.cell = cell
        for (n, seg) in segs.enumerated() {
            let (a, b) = seg
            let cx0 = cellOf(min(a[0], b[0]) - reach, cell), cx1 = cellOf(max(a[0], b[0]) + reach, cell)
            let cz0 = cellOf(min(a[1], b[1]) - reach, cell), cz1 = cellOf(max(a[1], b[1]) + reach, cell)
            for i in cx0...cx1 { for j in cz0...cz1 { cells[i * 100_003 + j, default: []].append(n) } }
        }
    }

    func callAsFunction(_ f: Footprint) -> Double {
        var d = Double.infinity
        var seen = Set<Int>()
        for i in cellOf(f.box.x0, cell)...cellOf(f.box.x1, cell) {
            for j in cellOf(f.box.z0, cell)...cellOf(f.box.z1, cell) {
                for n in cells[i * 100_003 + j] ?? [] {
                    if !seen.insert(n).inserted { continue }
                    d = min(d, segRectDistance(f, segs[n].0, segs[n].1))
                }
            }
        }
        return d
    }
}

// ---------------------------------------------------------------------------------------------
// Rooms, their walls and corners.

private struct RoomWall { var a: D2, b: D2, len: Double, u: D2, n: D2 }
private struct RoomCorner { var v: D2; var walls: [(w: RoomWall, u: D2)] }

private final class ScatterContext {
    var rooms: [Sector] = []
    var walls: [String: [RoomWall]] = [:]
    var corners: [String: [RoomCorner]] = [:]
    var frames: [(c: D2, width: Double)] = []
    var switches: [D2] = []
    var consoles: [Footprint] = []
    var nav: SegIndex

    init(nav: SegIndex) { self.nav = nav }
}

nonisolated(unsafe) private let ctxCache = GraphCache<ScatterContext>()

@inline(__always) private func sameCorner(_ p: D2, _ q: D2) -> Bool {
    // the JavaScript compares toFixed(4) strings
    (p[0] * 1e4).rounded() == (q[0] * 1e4).rounded() && (p[1] * 1e4).rounded() == (q[1] * 1e4).rounded()
}

private func context(_ level: Level, _ graph: NavGraph) -> ScatterContext {
    if let c = ctxCache.get(graph) { return c }
    let edges = openEdges(level)
    let live = Set(graph.nodes.map { $0.sector })
    let c = ScatterContext(nav: SegIndex(usedEdges(level, graph), NAV_CLEAR))
    c.rooms = level.sectors.filter { s in
        !NO_PROPS.contains { s.has($0) } && s.ceil - s.floor >= 2 && polyArea(s.poly) >= MIN_ROOM && live.contains(s.id)
    }
    for s in c.rooms {
        let ws: [RoomWall] = level.walls.filter { $0.kind == "solid" && $0.front == s.id && !edges.isGone($0) }.map { w in
            let len = hypot(w.b[0] - w.a[0], w.b[1] - w.a[1])
            let u = D2((w.b[0] - w.a[0]) / len, (w.b[1] - w.a[1]) / len)
            return RoomWall(a: w.a, b: w.b, len: len, u: u, n: D2(u[1], -u[0]))
        }.filter { $0.len >= 0.6 }
        c.walls[s.id] = ws
        var cs: [RoomCorner] = []
        for (i1, w1) in ws.enumerated() {
            for (i2, w2) in ws.enumerated() {
                if i1 == i2 || !sameCorner(w1.b, w2.a) { continue } // w1 ends where w2 starts: the corner at w1.b
                let v = w1.b, u1 = D2(-w1.u[0], -w1.u[1]), u2 = w2.u // along each wall, away from the corner
                if abs(u1[0] * u2[0] + u1[1] * u2[1]) > 0.05 { continue } // right angles only
                if !insidePoly(s.poly, v[0] + (u1[0] + u2[0]) * 0.1, v[1] + (u1[1] + u2[1]) * 0.1) { continue } // concave from inside
                cs.append(RoomCorner(v: v, walls: [(w1, u1), (w2, u2)]))
            }
        }
        c.corners[s.id] = cs
    }
    let frames = doorFrames(level)
    let switches = planSwitches(level, frames)
    c.frames = frames.map { ($0.c, $0.width) }
    c.switches = switches.map { D2($0.x, $0.z) }
    c.consoles = planConsoles(level, switches).map { q in
        footprint(x: q.x + q.nx * CONSOLE_DEPTH / 2, z: q.z + q.nz * CONSOLE_DEPTH / 2, yaw: q.yaw, w: CONSOLE_W, d: CONSOLE_DEPTH)
    }
    ctxCache.set(graph, c)
    return c
}

// ---------------------------------------------------------------------------------------------

/// See the header. Deterministic for a given rng state; never fails on a crowded room (it places fewer).
/// `avoid`: circles to keep off (the wet patches).
func scatterProps(_ level: Level, _ graph: NavGraph, _ rng: Rng, _ catalogue: [CatalogueEntry] = CATALOGUE,
                  avoid: [(x: Double, z: Double, r: Double)] = []) -> [PropPlacement] {
    let ctx = context(level, graph)
    var out: [PropPlacement] = [], fps: [Footprint] = []
    var groupId = 0
    // (a stable sort, as JavaScript's)
    let entries = catalogue.enumerated().sorted { a, b in
        let oa = ORDER[a.element.rule] ?? 0, ob = ORDER[b.element.rule] ?? 0
        return oa != ob ? oa < ob : a.offset < b.offset
    }.map { $0.element }

    func fits(_ p: PropPlacement, _ s: Sector, _ group: Int? = nil, _ pending: [(PropPlacement, Footprint)] = []) -> Footprint? {
        let f = footprint(p)
        // Wholly on this sector's floor: its outline sampled every 10 cm, and no corner of the room inside it.
        for i in 0..<4 {
            let a = f.corners[i], b = f.corners[(i + 1) % 4]
            let n = max(1, Int((hypot(b[0] - a[0], b[1] - a[1]) / 0.1).rounded(.up)))
            for k in 0..<n {
                if !insidePoly(s.poly, a[0] + ((b[0] - a[0]) * Double(k)) / Double(n), a[1] + ((b[1] - a[1]) * Double(k)) / Double(n)) { return nil }
            }
        }
        for q in s.poly where pointRectDistance(f, q[0], q[1]) < 0 { return nil }
        if ctx.nav(f) < NAV_CLEAR { return nil }
        for fr in ctx.frames where pointRectDistance(f, fr.c[0], fr.c[1]) < fr.width / 2 + DOOR_KEEP { return nil }
        for q in ctx.switches where pointRectDistance(f, q[0], q[1]) < SWITCH_KEEP { return nil }
        for g in ctx.consoles where rectGap(f, g) < CONSOLE_KEEP { return nil }
        for q in level.pois where pointRectDistance(f, q.x, q.z) < POI_KEEP { return nil }
        for a in avoid where pointRectDistance(f, a.x, a.z) < a.r { return nil }
        for i in fps.indices {
            let g = rectGap(f, fps[i])
            if g < (group != nil && out[i].group == group ? 0 : ITEM_GAP) { return nil }
        }
        for (_, q) in pending where rectGap(f, q) < 0 { return nil } // the cluster's members so far
        return f
    }
    /// `cluster`: the group this is a member of (its rule becomes "cluster").
    func make(_ e: CatalogueEntry, _ s: Sector, _ x: Double, _ z: Double, _ yaw: Double, _ scale: Double,
              side: Double? = nil, gap: Double? = nil, cluster: Int? = nil) -> PropPlacement {
        PropPlacement(name: e.name, rule: cluster != nil ? "cluster" : e.rule, sector: s.id, floor: s.floor, x: x, y: s.floor + (e.mount ?? 0), z: z,
                      yaw: yaw, scale: scale, w: e.footprint[0] * scale, d: e.footprint[1] * scale,
                      spin: e.round ? rng.range(0, Double.pi * 2) : 0, mount: e.mount, side: side, gap: gap, group: cluster)
    }
    func add(_ p: PropPlacement, _ f: Footprint) { out.append(p); fps.append(f) }

    // Mounted and leaning items touch their wall; the rest stand a hand's breadth off it at random.
    func flushGap(_ e: CatalogueEntry) -> Double? { e.mount != nil || e.flush ? FLUSH_GAP : nil }
    // Candidate spots by rule; each returns a placement or nil.
    func onWall(_ e: CatalogueEntry, _ s: Sector, _ scale: Double, _ cluster: Int?) -> PropPlacement? {
        let ws = ctx.walls[s.id] ?? []
        if ws.isEmpty { return nil }
        let w = e.footprint[0] * scale, d = e.footprint[1] * scale
        var r = rng.next() * ws.reduce(0.0) { $0 + $1.len }
        var wall = ws[0]
        for q in ws { wall = q; r -= q.len; if r < 0 { break } }
        if wall.len < w + 0.1 { return nil }
        let t = rng.range(w / 2 + 0.05, wall.len - w / 2 - 0.05), gap = flushGap(e) ?? rng.range(0.01, 0.035)
        let x = wall.a[0] + wall.u[0] * t + wall.n[0] * (gap + d / 2), z = wall.a[1] + wall.u[1] * t + wall.n[1] * (gap + d / 2)
        return make(e, s, x, z, atan2(wall.n[0], wall.n[1]), scale, gap: gap, cluster: cluster)
    }
    func inCorner(_ e: CatalogueEntry, _ s: Sector, _ scale: Double, _ cluster: Int?) -> PropPlacement? {
        let cs = ctx.corners[s.id] ?? []
        if cs.isEmpty { return nil }
        let c = rng.pick(cs)
        let k = rng.int(0, 1), back = c.walls[k], side = c.walls[1 - k]
        let w = e.footprint[0] * scale, d = e.footprint[1] * scale
        let gb = flushGap(e) ?? rng.range(0.01, 0.035), gs = rng.range(0.01, 0.035)
        // Back onto `back` (the item's x runs along it), a side onto `side`.
        let x = c.v[0] + back.u[0] * (gs + w / 2) + side.u[0] * (gb + d / 2)
        let z = c.v[1] + back.u[1] * (gs + w / 2) + side.u[1] * (gb + d / 2)
        let yaw = atan2(side.u[0], side.u[1])
        let ax = cos(yaw), az = -sin(yaw)
        let sd: Double = -(back.u[0] * ax + back.u[1] * az) > 0 ? 1 : -1 // which local x side faces the side wall
        return make(e, s, x, z, yaw, scale, side: sd, gap: gb, cluster: cluster)
    }
    func loose(_ e: CatalogueEntry, _ s: Sector, _ scale: Double, _ cluster: Int?) -> PropPlacement? {
        var x0 = Double.infinity, x1 = -Double.infinity, z0 = Double.infinity, z1 = -Double.infinity
        for q in s.poly { x0 = min(x0, q[0]); x1 = max(x1, q[0]); z0 = min(z0, q[1]); z1 = max(z1, q[1]) }
        let x = rng.range(x0, x1), z = rng.range(z0, z1)
        if !insidePoly(s.poly, x, z) || edgeDistance(s.poly, x, z) < 0.3 { return nil }
        let yaw = rng.range(-Double.pi, Double.pi)
        return make(e, s, x, z, yaw, scale, cluster: cluster)
    }
    typealias Spot = (CatalogueEntry, Sector, Double, Int?) -> PropPlacement?

    for s in ctx.rooms {
        let k = min(2.5, max(0.5, polyArea(s.poly) / 100))
        for e in entries {
            let n = Int((Double(rng.int(e.perRoom.0, e.perRoom.1)) * k + 0.5).rounded(.down)) // Math.round
            for _ in 0..<max(0, n) {
                let scale = e.vary ? rng.range(0.94, 1.06) : 1
                if e.rule != "cluster" {
                    let spot: Spot = e.rule == "wall" ? onWall : e.rule == "corner" ? inCorner : loose
                    for _ in 0..<TRIES {
                        if let p = spot(e, s, scale, nil), let f = fits(p, s) { add(p, f); break }
                    }
                    continue
                }
                // A cluster: an anchor on a wall, in a corner or loose, then neighbours touching it.
                let g = groupId
                groupId += 1
                let anchor = rng.next()
                let first: Spot = anchor < 0.5 ? onWall : anchor < 0.7 ? inCorner : loose
                let walled = anchor < 0.7
                var seed: (PropPlacement, Footprint)? = nil
                var t = 0
                while t < TRIES && seed == nil {
                    t += 1
                    if let p = first(e, s, scale, g), let f = fits(p, s, g) { seed = (p, f) }
                }
                guard let seed else { continue }
                seed.0.side = nil // a cluster's anchor is only a cluster member (the corner test is for corner items)
                seed.0.gap = nil
                var members = [seed]
                let want = rng.int(2, 5)
                t = 0
                while t < TRIES && members.count < want {
                    t += 1
                    let m = rng.pick(members).0
                    // A walled group runs along its wall (backs on the wall line); a loose one grows any of the four ways.
                    let (du, dv): (Double, Double) = rng.pick(walled ? [(1, 0), (-1, 0)] : [(1, 0), (-1, 0), (0, 1), (0, -1)])
                    let sc = e.vary ? rng.range(0.94, 1.06) : 1
                    let w = e.footprint[0] * sc, d = e.footprint[1] * sc
                    let gap = rng.range(TOUCH.0, TOUCH.1)
                    let along = du * (m.w / 2 + w / 2 + gap)
                    let across = dv != 0 ? dv * (m.d / 2 + d / 2 + gap) : (d - m.d) / 2 // same back line
                    let ax = cos(m.yaw), az = -sin(m.yaw), bx = sin(m.yaw), bz = cos(m.yaw)
                    let p = make(e, s, m.x + ax * along + bx * across, m.z + az * along + bz * across, m.yaw, sc, cluster: g)
                    if let f = fits(p, s, g, members) { members.append((p, f)) }
                }
                if members.count < 2 { continue }
                for (p, f) in members { add(p, f) }
            }
        }
    }
    return out
}

// ---------------------------------------------------------------------------------------------
// The walker's view of the props.

/// `propObstacles`' result: the footprints, and the distance in metres to the nearest one (negative inside),
/// infinity beyond REACH of every prop (bucketed, cheap enough for the walker's path building).
final class PropObstacles {
    let list: [Footprint]
    private var cells: [Int: [Int]] = [:]
    private let cell = 2.0

    init(_ list: [Footprint], _ REACH: Double) {
        self.list = list
        for (n, f) in list.enumerated() {
            for i in cellOf(f.box.x0 - REACH, cell)...cellOf(f.box.x1 + REACH, cell) {
                for j in cellOf(f.box.z0 - REACH, cell)...cellOf(f.box.z1 + REACH, cell) { cells[i * 100_003 + j, default: []].append(n) }
            }
        }
    }

    func distance(_ x: Double, _ z: Double) -> Double {
        var d = Double.infinity
        for n in cells[cellOf(x, cell) * 100_003 + cellOf(z, cell)] ?? [] { d = min(d, pointRectDistance(list[n], x, z)) }
        return d
    }
}

func propObstacles(_ placements: [PropPlacement], _ REACH: Double = 3) -> PropObstacles {
    PropObstacles(placements.map { footprint($0) }, REACH)
}

/// A copy of `graph` without the nodes within `node` m of a prop or the edges passing within `edge` m of one
/// (node ids renumbered, dense). The walker plans on it, so no route runs through a prop.
func blockNav(_ graph: NavGraph, _ obstacles: PropObstacles, node: Double = 0.45, edge: Double = 0.3) -> NavGraph {
    if obstacles.list.isEmpty { return graph }
    let keep = graph.nodes.filter { obstacles.distance($0.x, $0.z) >= node }
    var remap: [Int: Int] = [:]
    for (i, n) in keep.enumerated() { remap[n.id] = i }
    let nodes: [NavNode] = keep.enumerated().map { i, n in
        let c = NavNode(id: i, x: n.x, z: n.z, floor: n.floor, sector: n.sector)
        c.dead = n.dead
        return c
    }
    var edges: [Int: [NavEdge]] = [:]
    for n in keep {
        var out: [NavEdge] = []
        for e in graph.edges[n.id] ?? [] {
            guard let to = remap[e.to] else { continue }
            let m = graph.nodes[e.to]
            let L = hypot(m.x - n.x, m.z - n.z), steps = max(1, Int((L / 0.1).rounded(.up)))
            var ok = true
            var k = 1
            while k < steps && ok {
                if obstacles.distance(n.x + ((m.x - n.x) * Double(k)) / Double(steps), n.z + ((m.z - n.z) * Double(k)) / Double(steps)) < edge { ok = false }
                k += 1
            }
            if ok { var e2 = e; e2.to = to; out.append(e2) }
        }
        edges[remap[n.id]!] = out
    }
    return finish(NavGraph(nodes: nodes, edges: edges))
}

// ---------------------------------------------------------------------------------------------
// Pipes (Ruling R15) and wall decals.

private let PIPE_MATS = ["mat:rust", "mat:steel-brushed", "paint"]
private let PIPE_KEEP = 0.45 // m beyond a door's half width

/// One pipe run: `a`, `b` the centreline's ends [x, z]; `y` the top pipe's centre height (m); `r` the pipe
/// radius; `off` wall to centreline; `n` the unit normal into the room; `brackets` [x, z] on the centreline;
/// `mat` "mat:rust", "mat:steel-brushed" or "paint"; `count` parallel pipes stacked `pitch` apart, downwards
/// from y.
struct PipeRun {
    var sector: String
    var a: D2, b: D2
    var y: Double, r: Double, off: Double
    var n: D2
    var brackets: [D2]
    var mat: String
    var count: Int
    var pitch: Double
}

/// Pipe runs along solid walls of interior rooms and corridors, high enough that nothing passes under them
/// at less than 2.05 m. Runs stop short of door openings and wall ends, and end in an elbow into the wall
/// (Props.swift).
func planPipes(_ level: Level, _ rng: Rng) -> [PipeRun] {
    let edges = openEdges(level)
    let frames = doorFrames(level)
    var out: [PipeRun] = []
    for w in level.walls {
        if w.kind != "solid" || edges.isGone(w) { continue }
        guard let s = level.byId[w.front], !["slime", "window", "door", "lift", "sky"].contains(where: { s.has($0) }) else { continue }
        let corridor = s.has("corridor")
        let len = hypot(w.b[0] - w.a[0], w.b[1] - w.a[1])
        if len < 2.2 || rng.next() > (corridor ? 0.7 : 0.4) { continue } // not the short walls of single steps
        let count = rng.next() < 0.5 ? 1 : rng.int(2, 3)
        let r = rng.pick(count > 1 ? [0.025, 0.035] : [0.03, 0.045, 0.06])
        let pitch = 2 * r + rng.range(0.03, 0.06)
        let height = s.ceil - s.floor
        // Top pipe just under the ceiling in low rooms; higher rooms put it somewhere between 2.6 m and the ceiling.
        let top = height < 3.2 ? s.ceil - 0.06 - r : s.floor + min(height - 0.3, rng.range(2.6, 4.2))
        let bottom = top - Double(count - 1) * pitch - r
        if bottom < s.floor + 2.05 || top + r > s.ceil - 0.02 { continue }
        let u = D2((w.b[0] - w.a[0]) / len, (w.b[1] - w.a[1]) / len), n = D2(u[1], -u[0])
        let off = r + rng.range(0.05, 0.08)
        // Intervals along the wall kept clear of doors (frame centre projected onto the wall line, if close).
        var blocked: [(Double, Double)] = []
        for f in frames {
            let dx = f.c[0] - w.a[0], dz = f.c[1] - w.a[1]
            let t = dx * u[0] + dz * u[1], dist = abs(dx * n[0] + dz * n[1])
            if dist < f.width / 2 + 1.5 { blocked.append((t - f.width / 2 - PIPE_KEEP - 0.2, t + f.width / 2 + PIPE_KEEP + 0.2)) }
        }
        var spans: [(Double, Double)] = [(0.15, len - 0.15)]
        for (b0, b1) in blocked {
            spans = spans.flatMap { (a0, a1) -> [(Double, Double)] in
                b1 <= a0 || b0 >= a1 ? [(a0, a1)] : [(a0, b0), (b1, a1)].filter { $0.1 - $0.0 > 0 }
            }
        }
        let mat = rng.pick(PIPE_MATS)
        for (t0, t1) in spans {
            if t1 - t0 < 1.8 { continue }
            func P(_ t: Double) -> D2 { D2(w.a[0] + u[0] * t + n[0] * off, w.a[1] + u[1] * t + n[1] * off) }
            var brackets: [D2] = []
            let nb = max(2, Int(((t1 - t0 - 0.3) / 1.5).rounded(.up)) + 1)
            for k in 0..<nb { brackets.append(P(t0 + 0.15 + ((t1 - t0 - 0.3) * Double(k)) / Double(nb - 1))) }
            out.append(PipeRun(sector: s.id, a: P(t0), b: P(t1), y: top, r: r, off: off, n: n, brackets: brackets, mat: mat, count: count, pitch: pitch))
        }
    }
    return out
}

/// One wall decal: `kind` "grime", "corner" or "leak"; (x, z) its centre at the wall face; (nx, nz) the unit
/// normal into the room; `y0` its bottom (m); `w` x `h` its size (m); `strength` 0..1; `seed` 1...0x7fffffff;
/// a corner decal's `side` is the edge the corner is at: 1 the far end of the wall's direction, -1 the near end.
struct Decal {
    var kind: String
    var sector: String
    var x: Double, z: Double
    var nx: Double, nz: Double
    var y0: Double, w: Double, h: Double
    var strength: Double
    var seed: Int
    var side: Int? = nil
}

/// Decals on solid walls. Grime darkens the foot of a wall where the floor meets it, corner shade the meeting
/// of two walls, leaks run down from high up (rust or water).
func planDecals(_ level: Level, _ rng: Rng) -> [Decal] {
    let edges = openEdges(level)
    var out: [Decal] = []
    func ok(_ s: Sector?) -> Bool { s != nil && !["slime", "window", "door", "lift", "sky"].contains { s!.has($0) } }
    func put(_ kind: String, _ s: Sector, _ w0: Wall, _ t: Double, _ w: Double, _ y0: Double, _ h: Double, _ strength: Double, side: Int? = nil) {
        let len = hypot(w0.b[0] - w0.a[0], w0.b[1] - w0.a[1])
        let u = D2((w0.b[0] - w0.a[0]) / len, (w0.b[1] - w0.a[1]) / len)
        out.append(Decal(kind: kind, sector: s.id, x: w0.a[0] + u[0] * t, z: w0.a[1] + u[1] * t, nx: u[1], nz: -u[0], y0: y0, w: w, h: h,
                         strength: strength, seed: rng.int(1, 0x7fff_ffff), side: side))
    }
    struct StartKey: Hashable { let front: String; let x: Int; let z: Int }
    func k(_ front: String, _ p: D2) -> StartKey { StartKey(front: front, x: Int((p[0] * 1e4).rounded()), z: Int((p[1] * 1e4).rounded())) }
    let solids = level.walls.filter { $0.kind == "solid" && !edges.isGone($0) && ok(level.byId[$0.front]) }
    var startsAt: [StartKey: Wall] = [:]
    for w in solids { startsAt[k(w.front, w.a)] = w }
    for w in solids {
        let s = level.byId[w.front]!
        let len = hypot(w.b[0] - w.a[0], w.b[1] - w.a[1])
        let height = s.ceil - s.floor
        if len < 0.5 { continue }
        // Grime along the foot: one to three stretches.
        if rng.next() < 0.75 {
            var i = rng.int(1, 3)
            while i > 0 {
                i -= 1
                let gw = min(len - 0.1, rng.range(1, 4))
                if gw < 0.4 { break }
                let t = rng.range(gw / 2 + 0.05, len - gw / 2 - 0.05), h = min(height, rng.range(0.25, 0.7)), st = rng.range(0.35, 0.7)
                put("grime", s, w, t, gw, s.floor, h, st)
            }
        }
        // A corner where this wall ends and the next solid wall of the room begins (an inside corner).
        if let next = startsAt[k(w.front, w.b)] {
            let u1 = D2((w.b[0] - w.a[0]) / len, (w.b[1] - w.a[1]) / len)
            let l2 = hypot(next.b[0] - next.a[0], next.b[1] - next.a[1])
            let u2 = D2((next.b[0] - next.a[0]) / l2, (next.b[1] - next.a[1]) / l2)
            let cross = u1[0] * u2[1] - u1[1] * u2[0]
            let mid = D2(w.b[0] + (u2[0] - u1[0]) * 0.1, w.b[1] + (u2[1] - u1[1]) * 0.1)
            if abs(cross) > 0.3 && insidePoly(s.poly, mid[0], mid[1]) && rng.next() < 0.85 {
                let cw = min(rng.range(0.3, 0.6), len / 2, l2 / 2), ch = min(height, rng.range(1.5, height))
                let st = rng.range(0.3, 0.55)
                put("corner", s, w, len - cw / 2, cw, s.floor, ch, st, side: 1) // the corner at its right (u = 1) edge
                put("corner", s, next, cw / 2, cw, s.floor, ch, st, side: -1)
            }
        }
        // Leaks: streaks from high on the wall.
        if len > 1.2 && rng.next() < 0.45 {
            var i = rng.int(1, 2)
            while i > 0 {
                i -= 1
                let lw = rng.range(0.12, 0.45)
                let topY = s.floor + min(height - 0.05, rng.range(2.0, 4.5))
                let h = min(topY - s.floor, rng.range(0.8, 2.6))
                let t = rng.range(lw / 2 + 0.1, len - lw / 2 - 0.1), st = rng.range(0.4, 0.8)
                put("leak", s, w, t, lw, topY - h, h, st)
            }
        }
    }
    return out
}
