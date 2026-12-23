import Foundation

// Hangar — Navigation graph, as the web version's navgraph.js. Pure: no Metal.
//
// Nodes: a 1 m world-aligned grid inside every walkable sector (inset by `radius` from blocking
// walls) plus portal points every ~1 m along each passable shared edge between two sectors.
// Walkable = not `slime`, not `window` (a window sector is a sill between glass panes) and at
// least `minHeadroom` tall (door sectors use `ceil` as their OPEN height, Ruling R1).
// Edge kinds: 'walk' (flat), 'stairs' (floors differ, within maxStep), 'door' (touches a door
// sector), 'lift' (low <-> high ends of a lift). Coordinates are metres, x east / z south.

private let GRID = 1.0
private let CELL = 2.0 // spatial hash cell for wall segments
private let LIFT_WAIT = 6.0 // extra path cost (metres) for waiting on a lift
private let EPS = 1e-6

/// A node of the graph. A class: the builder retargets `sector`, marks `dead` and renumbers `id`.
final class NavNode {
    var id: Int
    let x: Double, z: Double
    let floor: Double
    var sector: String
    var dead = false

    init(id: Int, x: Double, z: Double, floor: Double, sector: String) {
        self.id = id; self.x = x; self.z = z; self.floor = floor; self.sector = sector
    }
}

/// `kind`: "walk", "stairs", "door" or "lift".
struct NavEdge {
    var to: Int
    var cost: Double
    var kind: String
}

/// `edges` maps a node id to its outgoing edges (the JavaScript's Map). `hash` is the spatial hash
/// `finish` builds for `nearestNode`.
final class NavGraph {
    var nodes: [NavNode]
    var edges: [Int: [NavEdge]]
    var hash: [Int: [NavNode]] = [:]

    init(nodes: [NavNode], edges: [Int: [NavEdge]]) { self.nodes = nodes; self.edges = edges }
}

private func distToSeg(_ x: Double, _ z: Double, _ a: D2, _ b: D2) -> Double {
    let dx = b[0] - a[0], dz = b[1] - a[1]
    let l2 = dx * dx + dz * dz
    var t = l2 > 0 ? ((x - a[0]) * dx + (z - a[1]) * dz) / l2 : 0
    t = t < 0 ? 0 : t > 1 ? 1 : t
    return hypot(x - (a[0] + t * dx), z - (a[1] + t * dz))
}

/// A directed polygon edge a→b, matched on exact coordinates (the JavaScript's string key).
private struct EKey: Hashable {
    let ax: Double, az: Double, bx: Double, bz: Double
    init(_ a: D2, _ b: D2) { ax = a[0]; az = a[1]; bx = b[0]; bz = b[1] }
}

private func isSlime(_ s: Sector) -> Bool { s.tags.contains("slime") }
private func isWindow(_ s: Sector) -> Bool { s.tags.contains("window") }
@inline(__always) private func cellKey(_ cx: Double, _ cz: Double) -> Int { Int(cx) * 100003 + Int(cz) }

/// Wall segments that stop a walker: solid edges and edges to slime/window/too-low sectors.
/// Cached per level and headroom; wall lookup is bucketed in CELL-metre cells.
final class NavBlockers {
    var segs: [(D2, D2)] = []
    var cells: [Int: [(D2, D2)]] = [:]
}

private func blockers(_ level: Level, _ minHeadroom: Double = 2.0) -> NavBlockers {
    if let r = level.blockCache[minHeadroom] { return r }
    func ok(_ s: Sector) -> Bool { !isSlime(s) && !isWindow(s) && s.ceil - s.floor >= minHeadroom - EPS }
    var owner: [EKey: Sector] = [:]
    for s in level.sectors { for (k, a) in s.poly.enumerated() { owner[EKey(a, s.poly[(k + 1) % s.poly.count])] = s } }
    let res = NavBlockers()
    for s in level.sectors {
        if !ok(s) { continue }
        for (k, a) in s.poly.enumerated() {
            let b = s.poly[(k + 1) % s.poly.count]
            let t = owner[EKey(b, a)]
            if t == nil || !ok(t!) { res.segs.append((a, b)) }
        }
    }
    for seg in res.segs {
        let (a, b) = seg
        let x0 = ((min(a[0], b[0]) - CELL) / CELL).rounded(.down), x1 = ((max(a[0], b[0]) + CELL) / CELL).rounded(.down)
        let z0 = ((min(a[1], b[1]) - CELL) / CELL).rounded(.down), z1 = ((max(a[1], b[1]) + CELL) / CELL).rounded(.down)
        var cx = x0
        while cx <= x1 {
            var cz = z0
            while cz <= z1 { res.cells[cellKey(cx, cz), default: []].append(seg); cz += 1 }
            cx += 1
        }
    }
    level.blockCache[minHeadroom] = res
    return res
}

/// Distance in metres from (x, z) to the nearest solid wall or slime/window edge.
/// Exact up to CELL metres; beyond that it falls back to a full scan.
func clearanceAt(_ level: Level, _ x: Double, _ z: Double, _ minHeadroom: Double = 2.0) -> Double {
    let bl = blockers(level, minHeadroom)
    var best = Double.infinity
    if let near = bl.cells[cellKey((x / CELL).rounded(.down), (z / CELL).rounded(.down))] {
        for (a, b) in near { best = min(best, distToSeg(x, z, a, b)) }
    }
    if best <= CELL { return best }
    for (a, b) in bl.segs { best = min(best, distToSeg(x, z, a, b)) }
    return best
}

func buildNavGraph(_ level: Level, radius: Double = 0.4, maxStep: Double = 0.72, minHeadroom: Double = 2.0) -> NavGraph {
    func walkable(_ s: Sector) -> Bool { !isSlime(s) && !isWindow(s) && s.ceil - s.floor >= minHeadroom - EPS }
    func clear(_ x: Double, _ z: Double) -> Double { clearanceAt(level, x, z, minHeadroom) }
    var nodes: [NavNode] = []
    var edges: [Int: [NavEdge]] = [:]
    final class Entry { var grid: [NavNode] = []; var portals: [NavNode] = [] }
    var bySector: [String: Entry] = [:] // sector id -> { grid: [], portals: [] }
    func entry(_ id: String) -> Entry {
        if let e = bySector[id] { return e }
        let e = Entry(); bySector[id] = e; return e
    }

    func addNode(_ x: Double, _ z: Double, _ floor: Double, _ sector: String) -> NavNode {
        let n = NavNode(id: nodes.count, x: x, z: z, floor: floor, sector: sector)
        nodes.append(n)
        edges[n.id] = []
        return n
    }
    struct Pair: Hashable { let a: Int, b: Int }
    var seen = Set<Pair>()
    func link(_ a: NavNode, _ b: NavNode, _ kind: String, _ cost: Double) {
        let k = a.id < b.id ? Pair(a: a.id, b: b.id) : Pair(a: b.id, b: a.id)
        if seen.contains(k) { return }
        seen.insert(k)
        edges[a.id]!.append(NavEdge(to: b.id, cost: cost, kind: kind))
        edges[b.id]!.append(NavEdge(to: a.id, cost: cost, kind: kind))
    }
    func dist(_ a: NavNode, _ b: NavNode) -> Double { hypot(a.x - b.x, a.z - b.z) }
    func kindOf(_ a: NavNode, _ b: NavNode, _ sa: Sector, _ sb: Sector) -> String {
        if sa.tags.contains("door") || sb.tags.contains("door") { return "door" }
        return abs(a.floor - b.floor) > 0.01 ? "stairs" : "walk"
    }
    // Straight run inside one sector, sampled every 0.25 m.
    // skipA/skipB drop the end samples: portal points sit on the polygon boundary, where the
    // inside test is unreliable.
    func runInside(_ s: Sector, _ a: NavNode, _ b: NavNode, _ needClear: Bool, _ skipA: Bool = false, _ skipB: Bool = false) -> Bool {
        let n = max(2, Int((dist(a, b) / 0.25).rounded(.up)))
        var i = skipA ? 1 : 0
        let last = skipB ? n - 1 : n
        while i <= last {
            let t = Double(i) / Double(n), x = a.x + (b.x - a.x) * t, z = a.z + (b.z - a.z) * t
            if !insidePoly(s.poly, x, z) { return false }
            if needClear && clear(x, z) < radius - 0.05 { return false }
            i += 1
        }
        return true
    }

    // 1. Grid nodes.
    let walk = level.sectors.filter(walkable)
    for s in walk {
        var x0 = Double.infinity, x1 = -Double.infinity, z0 = Double.infinity, z1 = -Double.infinity
        for p in s.poly { x0 = min(x0, p[0]); x1 = max(x1, p[0]); z0 = min(z0, p[1]); z1 = max(z1, p[1]) }
        let e = entry(s.id)
        var gx = (x0 / GRID).rounded(.up)
        while gx * GRID <= x1 {
            var gz = (z0 / GRID).rounded(.up)
            while gz * GRID <= z1 {
                let x = gx * GRID, z = gz * GRID
                if insidePoly(s.poly, x, z) && clear(x, z) >= radius { e.grid.append(addNode(x, z, s.floor, s.id)) }
                gz += 1
            }
            gx += 1
        }
    }

    // 2. Walk edges between neighbouring grid nodes of the same sector.
    for s in walk {
        let grid = entry(s.id).grid
        var at: [Pair: NavNode] = [:]
        for n in grid { at[Pair(a: Int((n.x / GRID).rounded()), b: Int((n.z / GRID).rounded()))] = n }
        for n in grid {
            let gx = Int((n.x / GRID).rounded()), gz = Int((n.z / GRID).rounded())
            for (dx, dz) in [(1, 0), (0, 1), (1, 1), (1, -1)] {
                if let m = at[Pair(a: gx + dx, b: gz + dz)], runInside(s, n, m, true) { link(n, m, kindOf(n, m, s, s), dist(n, m)) }
            }
        }
    }

    // 3. Portal points along passable shared edges.
    var owner: [EKey: Int] = [:]
    for (i, s) in level.sectors.enumerated() { for (k, a) in s.poly.enumerated() { owner[EKey(a, s.poly[(k + 1) % s.poly.count])] = i } }
    var liftOf: [String: LiftDef] = [:]
    for l in level.lifts { liftOf[l.sector] = l }
    var liftTops: [(lift: Sector, top: NavNode)] = [] // { lift sector, portal node }
    for (i, s) in level.sectors.enumerated() {
        if !walkable(s) { continue }
        for (k, a) in s.poly.enumerated() {
            let b = s.poly[(k + 1) % s.poly.count]
            guard let j = owner[EKey(b, a)], j >= i else { continue }
            let t = level.sectors[j]
            if !walkable(t) { continue }
            // Physical opening (Ruling R8): a lintel under 2 m would graze the 1.7 m eye.
            let headroom = min(s.ceil, t.ceil) - max(s.floor, t.floor)
            let step = abs(s.floor - t.floor)
            let passable = step <= maxStep + EPS && headroom >= minHeadroom - EPS
            // A lift sector meets its high landing with a step too tall to walk: the lift covers it.
            let lift = liftOf[s.id] ?? liftOf[t.id]
            let liftEdge = lift != nil && !passable && headroom >= minHeadroom - EPS &&
                abs((liftOf[s.id] != nil ? t : s).floor - lift!.high) < 0.05
            if !passable && !liftEdge { continue }
            let len = hypot(b[0] - a[0], b[1] - a[1])
            let cnt = max(1, Int((len / GRID).rounded()))
            var made: [NavNode] = []
            for q in 0..<cnt {
                let f = (Double(q) + 0.5) / Double(cnt), x = a[0] + (b[0] - a[0]) * f, z = a[1] + (b[1] - a[1]) * f
                if clear(x, z) < radius - EPS { continue }
                let hi = s.floor >= t.floor ? s : t
                let p = addNode(x, z, hi.floor, hi.id)
                made.append(p)
                if passable { entry(s.id).portals.append(p); entry(t.id).portals.append(p) }
            }
            if liftEdge && !made.isEmpty {
                // One lift connection per landing: use the point with the most clearance.
                var top = made[0]
                for p in made.dropFirst() where clear(p.x, p.z) > clear(top.x, top.z) { top = p }
                let landing = liftOf[s.id] != nil ? t : s
                top.sector = landing.id
                entry(landing.id).portals.append(top)
                liftTops.append((lift: liftOf[s.id] != nil ? s : t, top: top))
                for p in made where p !== top { edges[p.id] = nil; p.dead = true }
            }
        }
    }

    // 4. Link portal points to the grid nodes of each sector they touch (or to each other in thin
    //    sectors such as doors that have no grid node of their own).
    for s in walk {
        let e = entry(s.id)
        let grid = e.grid
        let ps = e.portals.filter { !$0.dead }
        for p in ps {
            let mine = grid.filter { runInside(s, p, $0, false, true) }.sorted { dist(p, $0) < dist(p, $1) }
            let near = mine.filter { dist(p, $0) <= 1.6 }
            for n in near.isEmpty ? Array(mine.prefix(1)) : near {
                // The portal's floor is its higher side, so the kind follows the real floor difference.
                link(p, n, kindOf(p, n, s, s), dist(p, n))
            }
        }
        if grid.isEmpty {
            for u in 0..<ps.count {
                for v in (u + 1)..<max(ps.count, u + 1) {
                    let d = dist(ps[u], ps[v])
                    if d > 0.01 && d <= 8 && runInside(s, ps[u], ps[v], false, true, true) { link(ps[u], ps[v], kindOf(ps[u], ps[v], s, s), d) }
                }
            }
        }
    }

    // 5. Lifts: the low end is the nearest grid node of the lift sector (or its centroid).
    for (ls, top) in liftTops {
        let grid = entry(ls.id).grid
        var low = grid.sorted { dist(top, $0) < dist(top, $1) }.first
        if low == nil {
            let cx = ls.poly.reduce(0.0) { $0 + $1[0] } / Double(ls.poly.count)
            let cz = ls.poly.reduce(0.0) { $0 + $1[1] } / Double(ls.poly.count)
            low = addNode(cx, cz, ls.floor, ls.id)
        }
        link(low!, top, "lift", dist(low!, top) + LIFT_WAIT)
    }

    // Drop dead (unused lift-landing) points from the arrays, keeping ids dense.
    let keep = nodes.filter { !$0.dead }
    if keep.count != nodes.count {
        var remap: [Int: Int] = [:]
        for (i, n) in keep.enumerated() { remap[n.id] = i }
        var e2: [Int: [NavEdge]] = [:]
        for n in keep { e2[remap[n.id]!] = edges[n.id]!.map { NavEdge(to: remap[$0.to]!, cost: $0.cost, kind: $0.kind) } }
        for (i, n) in keep.enumerated() { n.id = i }
        return finish(NavGraph(nodes: keep, edges: e2))
    }
    return finish(NavGraph(nodes: nodes, edges: edges))
}

// Spatial hash for nearestNode. Also called for graphs derived from this one (scatter.blockNav).
private let HASH = 4.0
@discardableResult func finish(_ graph: NavGraph) -> NavGraph {
    var cells: [Int: [NavNode]] = [:]
    for n in graph.nodes {
        cells[cellKey((n.x / HASH).rounded(.down), (n.z / HASH).rounded(.down)), default: []].append(n)
    }
    graph.hash = cells
    return graph
}

/// Nearest node to (x, z); with floorY, height difference counts as distance.
func nearestNode(_ graph: NavGraph, _ x: Double, _ z: Double, _ floorY: Double? = nil) -> Int? {
    if graph.nodes.isEmpty { return nil }
    let cells = graph.hash
    let cx = Int((x / HASH).rounded(.down)), cz = Int((z / HASH).rounded(.down))
    var best: NavNode? = nil, bd = Double.infinity
    for r in 0..<4000 {
        // Anything in ring r is at least (r - 1) * HASH away.
        if best != nil && Double(r - 1) * HASH > bd { break }
        for i in -r...r {
            for j in -r...r {
                if max(abs(i), abs(j)) != r { continue }
                guard let list = cells[(cx + i) * 100003 + (cz + j)] else { continue }
                for n in list {
                    let dy = floorY == nil ? 0 : n.floor - floorY!
                    let d = hypot3(n.x - x, n.z - z, dy)
                    if d < bd { bd = d; best = n }
                }
            }
        }
        if best == nil && r > 3900 { break }
    }
    return best?.id
}

/// A* over the graph; returns node ids from `fromId` to `toId`, or nil if not connected.
func findPath(_ graph: NavGraph, _ fromId: Int, _ toId: Int) -> [Int]? {
    let nodes = graph.nodes, edges = graph.edges
    guard fromId >= 0, fromId < nodes.count, toId >= 0, toId < nodes.count else { return nil }
    if fromId == toId { return [fromId] }
    let T = nodes[toId]
    func h(_ n: NavNode) -> Double { hypot(n.x - T.x, n.z - T.z) }
    var g: [Int: Double] = [fromId: 0]
    var prev: [Int: Int] = [:]
    var done = Set<Int>()
    // Binary min-heap of [f, id].
    var heap: [(Double, Int)] = [(h(nodes[fromId]), fromId)]
    func push(_ it: (Double, Int)) {
        heap.append(it)
        var i = heap.count - 1
        while i > 0 {
            let p = (i - 1) >> 1
            if heap[p].0 <= heap[i].0 { break }
            heap.swapAt(p, i)
            i = p
        }
    }
    func pop() -> (Double, Int) {
        let top = heap[0], last = heap.removeLast()
        if !heap.isEmpty {
            heap[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < heap.count && heap[l].0 < heap[m].0 { m = l }
                if r < heap.count && heap[r].0 < heap[m].0 { m = r }
                if m == i { break }
                heap.swapAt(m, i)
                i = m
            }
        }
        return top
    }
    while !heap.isEmpty {
        let (_, id) = pop()
        if done.contains(id) { continue }
        if id == toId {
            var path = [id]
            while let p = prev[path[0]] { path.insert(p, at: 0) }
            return path
        }
        done.insert(id)
        for e in edges[id] ?? [] {
            let ng = g[id]! + e.cost
            if ng < (g[e.to] ?? .infinity) {
                g[e.to] = ng
                prev[e.to] = id
                push((ng + h(nodes[e.to]), e.to))
            }
        }
    }
    return nil
}
