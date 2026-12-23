import Foundation

// Hangar — Reflection plan: where the room probes sit, where the floors are wet, and where the slime's glow
// lights come from. Pure: no Metal (Probes.swift and Slime.swift build the GPU side). As the web version's
// wetplan.js.
//
// Rooms are lightplan's rooms (sectors joined across shared edges, split at corridors, doors and sills).

let EYE = 1.7
let MIN_PROBE_ROOM = 8.0 // m²: smaller rooms (sills, doors, single steps) share the nearest probe
let SLIME_DROP = 0.15 // m: the slime surface sits this far below its sector's floor
let SLIME_LIGHT_SPACING = 6.0 // m: one glow light per 6 m of pool
let SLIME_LIGHT_HEIGHT = 0.8
let SLIME_LIGHT_LOW = 0.25
private let WET_TRIES = 200
private let NO_WET = ["slime", "walkway", "window", "door", "lift", "sky"]

func polyArea(_ poly: [D2]) -> Double {
    var s = 0.0
    for i in poly.indices { let p1 = poly[i], p2 = poly[(i + 1) % poly.count]; s += p2[0] * p1[1] - p1[0] * p2[1] }
    return abs(s / 2)
}

/// Distance from (x, z) to the nearest edge of `poly`.
func edgeDistance(_ poly: [D2], _ x: Double, _ z: Double) -> Double {
    var d = Double.infinity
    for i in poly.indices {
        let ax = poly[i][0], az = poly[i][1], bx = poly[(i + 1) % poly.count][0], bz = poly[(i + 1) % poly.count][1]
        let ex = bx - ax, ez = bz - az
        var l2 = ex * ex + ez * ez
        if l2 == 0 { l2 = 1 }
        let t = max(0, min(1, ((x - ax) * ex + (z - az) * ez) / l2))
        d = min(d, hypot(ax + ex * t - x, az + ez * t - z))
    }
    return d
}

private struct Box { var x0 = Double.infinity, z0 = Double.infinity, x1 = -Double.infinity, z1 = -Double.infinity }

private func bbox(_ polys: [[D2]]) -> Box {
    var b = Box()
    for p in polys { for q in p { b.x0 = min(b.x0, q[0]); b.z0 = min(b.z0, q[1]); b.x1 = max(b.x1, q[0]); b.z1 = max(b.z1, q[1]) } }
    return b
}

/// The rooms and their sectors, in the order a room's first sector appears in the level (a JavaScript Map).
private func groups(_ level: Level) -> [(room: Int, ss: [Sector])] {
    let rooms = lightRooms(level)
    var by: [(room: Int, ss: [Sector])] = []
    var index: [Int: Int] = [:]
    for s in level.sectors {
        let r = rooms[s.id]!
        if let i = index[r] { by[i].ss.append(s) } else { index[r] = by.count; by.append((r, [s])) }
    }
    return by
}

struct Probe: PlanPoint { var x: Double, y: Double, z: Double; var room: Int }
struct ProbePlan { var probes: [Probe]; var bySector: [String: Int] }

/// Probe placement: { probes: [{ x, y, z, room }], bySector: [sectorId: probeIndex] }. A room of at least
/// MIN_PROBE_ROOM m² gets one probe at eye height, at the walkable point (0.5 m grid, not over slime, at least
/// 0.4 m from a sector edge where possible) nearest the room's area-weighted centre. Smaller rooms use the
/// nearest probe.
func planProbes(_ level: Level) -> ProbePlan {
    var probes: [Probe] = [], bySector: [String: Int] = [:]
    var small: [(ss: [Sector], x: Double, z: Double)] = []
    for (room, ss) in groups(level) {
        var A = 0.0, cx = 0.0, cz = 0.0
        for s in ss {
            let a = polyArea(s.poly)
            var mx = 0.0, mz = 0.0
            for p in s.poly { mx += p[0]; mz += p[1] }
            A += a; cx += (a * mx) / Double(s.poly.count); cz += (a * mz) / Double(s.poly.count)
        }
        if A < MIN_PROBE_ROOM { small.append((ss, cx / (A == 0 ? 1 : A), cz / (A == 0 ? 1 : A))); continue }
        cx /= A; cz /= A
        let stand = ss.filter { !$0.tags.contains("slime") && !$0.tags.contains("window") }
        let box = bbox(stand.map { $0.poly })
        var best: (d: Double, x: Double, z: Double, s: Sector)? = nil
        for clear in [0.4, 0] {
            var x = box.x0 + 0.25
            while x < box.x1 {
                var z = box.z0 + 0.25
                while z < box.z1 {
                    if let s = stand.first(where: { insidePoly($0.poly, x, z) }), !(edgeDistance(s.poly, x, z) < clear) {
                        let d = hypot(x - cx, z - cz)
                        if best == nil || d < best!.d { best = (d, x, z, s) }
                    }
                    z += 0.5
                }
                x += 0.5
            }
            if best != nil { break }
        }
        guard let b = best else { small.append((ss, cx, cz)); continue }
        let y = min(b.s.floor + EYE, b.s.ceil - 0.25)
        probes.append(Probe(x: b.x, y: y, z: b.z, room: room))
        let i = probes.count - 1
        for s in ss { bySector[s.id] = i }
    }
    for g in small {
        var bi = 0, bd = Double.infinity
        for (i, p) in probes.enumerated() { let d = hypot(p.x - g.x, p.z - g.z); if d < bd { bd = d; bi = i } }
        for s in g.ss { bySector[s.id] = bi }
    }
    return ProbePlan(probes: probes, bySector: bySector)
}

/// A puddle: radius r in metres, stretched along its rotated x by `stretch`; `shape` seeds its outline (Wet.swift).
struct WetPatch {
    var x: Double, y: Double, z: Double
    var sector: String
    var r: Double, stretch: Double, rot: Double, roughness: Double
    var shape: Int
}

/// Wet patches: 2 to 5 per room with dry floor to spare (at least MIN_PROBE_ROOM m² of floor that is not
/// slime, walkway, sill, door, lift or open sky), each wholly inside one sector. About two in three are
/// dropped near a ceiling fixture (0.6 to 2.5 m off its foot), where a puddle catches the lamp; the rest
/// anywhere on the room's floor. `fixtures` is the light plan (annotated with rooms).
func planWetPatches(_ level: Level, _ fixtures: [Fixture], _ rng: Rng) -> [WetPatch] {
    var out: [WetPatch] = []
    for (room, ss) in groups(level) {
        let dry = ss.filter { s in !NO_WET.contains { s.tags.contains($0) } }
        let area = dry.reduce(0.0) { $0 + polyArea($1.poly) }
        if area < MIN_PROBE_ROOM { continue }
        let box = bbox(dry.map { $0.poly })
        let lamps = fixtures.filter { $0.room == room && $0.kind != "emergency" && !$0.dead }
        let n = rng.int(2, 5)
        var placed = 0
        var tries = 0
        while tries < WET_TRIES && placed < n {
            defer { tries += 1 }
            // A small or crowded room still gets its patches: after every 40 failed tries the patches shrink.
            let shrink = [1, 0.7, 0.45, 0.3, 0.2][tries / 40]
            // No patch longer than a quarter of the room's size across, so a small room has space for two.
            let stretch = rng.range(1, 1.7), r = min(rng.range(0.35, 1.0), area.squareRoot() / 4 / stretch) * shrink
            var x: Double, z: Double
            if !lamps.isEmpty && tries < 80 && rng.next() < 0.65 {
                let f = lamps[Int((rng.next() * Double(lamps.count)).rounded(.down))]
                let a = rng.range(0, Double.pi * 2), d = rng.range(0.6, 2.5)
                x = f.x + cos(a) * d; z = f.z + sin(a) * d
            } else {
                x = rng.range(box.x0, box.x1); z = rng.range(box.z0, box.z1)
            }
            let reach = r * stretch
            guard let s = dry.first(where: { insidePoly($0.poly, x, z) }), !(edgeDistance(s.poly, x, z) < reach + 0.1) else { continue }
            if out.contains(where: { hypot($0.x - x, $0.z - z) < $0.r * $0.stretch + reach + 0.3 }) { continue }
            let rot = rng.range(0, Double.pi), roughness = rng.range(0.05, 0.15), shape = rng.int(1, 0x7fff_ffff)
            out.append(WetPatch(x: x, y: s.floor, z: z, sector: s.id, r: r, stretch: stretch, rot: rot, roughness: roughness, shape: shape))
            placed += 1
        }
    }
    return out
}

/// One of the slime's glow lights (see `slimeLightPoints`).
struct SlimeLightPoint: PlanPoint {
    var x: Double, y: Double, z: Double
    var sector: String
    var clear: Double, power: Double
}

/// The slime's glow lights, the full plan: one point per SLIME_LIGHT_SPACING m square of pool. A pool here is
/// every slime sector at one surface height together with the walkway sectors over it (the slime runs on
/// under the grating, slimeUnder). Each grid cell holding at least MIN_CELL_POOL m² of pool gets the point
/// (on a 0.5 m sub-grid) farthest from the pool's outer edge, so narrow pools still get theirs; points closer
/// than SLIME_LIGHT_MIN_CLEAR to the edge are dropped (a point light hard by a wall burns a hot spot into it).
/// SLIME_LIGHT_HEIGHT above the surface (SLIME_LIGHT_LOW under the walkway). Only the nearest few are live (Slime.swift).
private let MIN_CELL_POOL = 12.0 // m²: a third of a cell; a sliver of pool in a cell is lit from the next
let SLIME_LIGHT_MIN_CLEAR = 0.35
func slimeLightPoints(_ level: Level, _ spacing: Double = SLIME_LIGHT_SPACING) -> [SlimeLightPoint] {
    let under = slimeUnder(level)
    var pools: [(y: Double, ss: [Sector])] = [] // surface y -> sectors
    for s in level.sectors {
        if !s.tags.contains("slime") && under[s.id] == nil { continue }
        let raw = s.tags.contains("slime") ? s.floor - SLIME_DROP : under[s.id]!
        let y = (raw * 1e4).rounded() / 1e4
        if let i = pools.firstIndex(where: { $0.y == y }) { pools[i].ss.append(s) } else { pools.append((y, [s])) }
    }
    var out: [SlimeLightPoint] = []
    for (y, ss) in pools {
        // Outer edges of the pool: edges no other sector of the pool shares.
        var edges = Set<EdgeKey>()
        for s in ss { for (i, a) in s.poly.enumerated() { edges.insert(EdgeKey(a, s.poly[(i + 1) % s.poly.count])) } }
        var rim: [[D2]] = []
        for s in ss {
            for (i, a) in s.poly.enumerated() {
                let b = s.poly[(i + 1) % s.poly.count]
                if !edges.contains(EdgeKey(b, a)) { rim.append([a, b]) }
            }
        }
        func clearAt(_ x: Double, _ z: Double) -> Double { rim.reduce(Double.infinity) { min($0, edgeDistance($1, x, z)) } }
        let box = bbox(ss.map { $0.poly })
        var cx = box.x0
        while cx < box.x1 {
            var cz = box.z0
            while cz < box.z1 {
                var best: (x: Double, z: Double, sector: String, clear: Double)? = nil
                var n = 0
                var x = cx + 0.25
                while x < min(cx + spacing, box.x1) {
                    var z = cz + 0.25
                    while z < min(cz + spacing, box.z1) {
                        if let s = ss.first(where: { insidePoly($0.poly, x, z) }) {
                            n += 1
                            let c = clearAt(x, z)
                            if best == nil || c > best!.clear { best = (x, z, s.id, c) }
                        }
                        z += 0.5
                    }
                    x += 0.5
                }
                if let b = best, Double(n) * 0.25 >= MIN_CELL_POOL && b.clear >= SLIME_LIGHT_MIN_CLEAR {
                    // Under the walkway's deck a light 0.8 m up would sit 0.3 m below the bars and burn them white: there it
                    // floats just over the surface (SLIME_LIGHT_LOW), 0.85 m below the deck.
                    let low = under[b.sector] != nil
                    // It is also dimmer (power): the deck's underside is what it lights most, and a bright underside would
                    // reflect as bright as the glow, losing the walkway's dark band in the pool.
                    out.append(SlimeLightPoint(x: b.x, y: y + (low ? SLIME_LIGHT_LOW : SLIME_LIGHT_HEIGHT), z: b.z, sector: b.sector, clear: b.clear, power: low ? 0.15 : 1))
                }
                cz += spacing
            }
            cx += spacing
        }
    }
    return out
}

/// Skirts below every slime pool's rim, in wallQuads' format: from `depth` below the sector's floor up to the
/// floor, facing into the pool, along every edge that does not border another pool or the walkway (under the
/// walkway the slime runs on). The pool's own floor is hidden, so without these the gap between the rim and
/// the slime surface (SLIME_DROP lower) would show the void.
func slimeSkirts(_ level: Level, _ depth: Double = 0.6, _ tile: Double = 2) -> [WallQuad] {
    var owner: [EdgeKey: Sector] = [:]
    for s in level.sectors { for (i, a) in s.poly.enumerated() { owner[EdgeKey(a, s.poly[(i + 1) % s.poly.count])] = s } }
    let pools = slimeUnder(level)
    var out: [WallQuad] = []
    for s in level.sectors where s.tags.contains("slime") || pools[s.id] != nil {
        let mat = String(s.matTag!.dropFirst(4))
        // A walkway's skirt reaches from its deck down past the slime under it.
        let y0 = s.tags.contains("slime") ? s.floor - depth : pools[s.id]! - depth + SLIME_DROP
        for (i, a) in s.poly.enumerated() {
            let b = s.poly[(i + 1) % s.poly.count]
            let nb = owner[EdgeKey(b, a)]
            if let nb, nb.tags.contains("slime") || nb.tags.contains("walkway") { continue }
            let ax = a[0], az = a[1], bx = b[0], bz = b[1]
            var len = hypot(bx - ax, bz - az)
            if len == 0 { len = 1 }
            let y1 = s.floor
            out.append(WallQuad(
                corners: [D3(ax, y0, az), D3(bx, y0, bz), D3(bx, y1, bz), D3(ax, y1, az)],
                uv: [D2(0, y0 / tile), D2(len / tile, y0 / tile), D2(len / tile, y1 / tile), D2(0, y1 / tile)],
                normal: D3((bz - az) / len, 0, -(bx - ax) / len), mat: mat, sector: s.id, kind: "skirt", back: nb?.id))
        }
    }
    return out
}

/// [walkwaySectorId: slime surface y] for every walkway sector over a pool: the slime runs on under the
/// open grating at the height of the pools it drops to (the lowest, if several).
func slimeUnder(_ level: Level) -> [String: Double] {
    var out: [String: Double] = [:]
    for w in level.walls {
        guard w.kind == "lower", let back = w.back else { continue }
        let top = level.byId[back]!, bottom = level.byId[w.front]!
        if !top.tags.contains("walkway") || !bottom.tags.contains("slime") { continue }
        let y = bottom.floor - SLIME_DROP
        out[top.id] = min(out[top.id] ?? .infinity, y)
    }
    return out
}
