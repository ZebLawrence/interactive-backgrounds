import Foundation

// Hangar — Grate plan: where the walkway's bar grating, frame, railings and supports go. Pure: no Metal
// (Grate.swift turns the plan into meshes). As the web version's grateplan.js.
//
// The walkway sectors (tag `walkway`) float over the slime: every edge of theirs is a drop (a lower wall
// down to a slime sector), an opening (to another walkway sector or a room at the same floor) or a solid
// wall. Drop edges get a stringer and a railing; openings get a cross beam and stay open (that is where
// the walkway meets the landings); bearing bars in each sector run parallel to its longest opening, so
// they cross the walking direction as on a real bridge. Proportions are real industrial bar grating
// (welded, 30 x 5 mm bearing bars at 35 mm pitch, i.e. 30 mm clear, cross bars 6 mm at 100 mm) and an
// OSHA-style guardrail (top rail 1.07 m, mid rail 0.53 m, 100 mm toe plate, posts at most 1.5 m apart).

enum GRATE {
    static let pitch = 0.035 // bearing bar centres
    static let barT = 0.005 // bearing bar thickness
    static let barD = 0.03 // bearing bar depth
    static let crossPitch = 0.1
    static let crossW = 0.006 // cross bars: 6 mm square, flush with the top
    static let band = 0.006 // banding bar thickness round every panel (same depth as the bearing bars)
    static let stringerD = 0.2 // C200 channel under drop edges
    static let beamD = 0.15 // cross beam under openings
}

enum RAIL {
    static let top = 1.07, mid = 0.53, toe = 0.1, spacing = 1.5, inset = 0.045, pipeR = 0.0215
}

private let SUPPORT_SPAN = 5.0 // m: a column under a stringer at least this often

/// A bar as [x0, z0, x1, z1].
typealias D4 = SIMD4<Double>

/// The JavaScript's `key`: a point to three decimals.
private func key(_ p: D2) -> PtKey { PtKey(p, scale: 1e3) }
private func sameEdge(_ a: D2, _ b: D2, _ c: D2, _ d: D2) -> Bool {
    (key(a) == key(c) && key(b) == key(d)) || (key(a) == key(d) && key(b) == key(c))
}

/// An edge of a walkway sector: `kind` "drop", "open" or "wall"; for a drop, the sector below and its floor.
struct GrateEdge {
    var a: D2, b: D2
    var kind: String
    var below: String?
    var belowFloor: Double?
}

/// A walkway sector: `dir` is the unit direction of its bearing bars.
struct GrateSector {
    var id: String
    var poly: [D2]
    var y: Double
    var dir: D2
    var edges: [GrateEdge]
}

/// A polyline inset RAIL.inset into the walkway along chained drop edges.
struct GrateRail { var y: Double; var points: [D2] }
/// A beam under a walkway edge (drops: stringers); `inward` points into the walkway.
struct GrateBeam { var a: D2, b: D2; var y: Double, depth: Double; var inward: D2; var kind: String }
/// A square column from under a stringer down into the slime.
struct GrateSupport { var x: Double, z: Double, top: Double, bottom: Double }

struct WalkwayPlan {
    var sectors: [GrateSector]
    var rails: [GrateRail]
    var beams: [GrateBeam]
    var supports: [GrateSupport]
}

/// The walkway as { sectors, rails, supports, beams }.
func walkwayPlan(_ level: Level) -> WalkwayPlan {
    let ws = level.sectors.filter { $0.tags.contains("walkway") }
    let sectors: [GrateSector] = ws.map { s in
        let edges: [GrateEdge] = s.poly.enumerated().map { i, a in
            let b = s.poly[(i + 1) % s.poly.count]
            var kind = "open"
            var below: Sector? = nil
            for w in level.walls {
                if !sameEdge(a, b, w.a, w.b) { continue }
                if w.kind == "lower" && w.back == s.id { kind = "drop"; below = level.byId[w.front] }
                else if w.kind == "solid" && w.front == s.id { kind = "wall" }
            }
            return GrateEdge(a: a, b: b, kind: kind, below: below?.id, belowFloor: below?.floor)
        }
        var best: GrateEdge? = nil, len = -1.0
        for e in edges {
            let l = hypot(e.b[0] - e.a[0], e.b[1] - e.a[1])
            if e.kind == "open" && l > len { len = l; best = e }
        }
        if best == nil { for e in edges { let l = hypot(e.b[0] - e.a[0], e.b[1] - e.a[1]); if l > len { len = l; best = e } } }
        let dir = D2((best!.b[0] - best!.a[0]) / len, (best!.b[1] - best!.a[1]) / len)
        return GrateSector(id: s.id, poly: s.poly, y: s.floor, dir: dir, edges: edges)
    }

    // Inward normal of an edge of sector s: the side of the edge where the sector is.
    func inward(_ s: GrateSector, _ a: D2, _ b: D2) -> D2 {
        let dx = b[0] - a[0], dz = b[1] - a[1]
        var l = hypot(dx, dz)
        if l == 0 { l = 1 }
        let n = D2(-dz / l, dx / l)
        let mx = (a[0] + b[0]) / 2, mz = (a[1] + b[1]) / 2
        return sectorAt(level, mx + n[0] * 0.05, mz + n[1] * 0.05)?.id == s.id ? n : D2(-n[0], -n[1])
    }

    // Beams: one per distinct edge (shared openings between two walkway sectors once).
    var beams: [GrateBeam] = []
    var seen = Set<EdgeKey>()
    for s in sectors {
        for e in s.edges {
            // The unordered pair of end points (the JavaScript sorts the two key strings).
            let ka = key(e.a), kb = key(e.b)
            let first = (ka.x, ka.z) <= (kb.x, kb.z)
            let k = first ? EdgeKey(e.a, e.b, scale: 1e3) : EdgeKey(e.b, e.a, scale: 1e3)
            if !seen.insert(k).inserted { continue }
            beams.append(GrateBeam(a: e.a, b: e.b, y: s.y, depth: e.kind == "drop" ? GRATE.stringerD : GRATE.beamD, inward: inward(s, e.a, e.b), kind: e.kind))
        }
    }

    // Rails: chain the drop edges end to end.
    struct Drop { var a: D2, b: D2, n: D2; var y: Double; var belowFloor: Double? }
    var drops: [Drop] = []
    for s in sectors { for e in s.edges where e.kind == "drop" { drops.append(Drop(a: e.a, b: e.b, n: inward(s, e.a, e.b), y: s.y, belowFloor: e.belowFloor)) } }
    var ends: [PtKey: [Int]] = [:]
    for (i, d) in drops.enumerated() { for p in [d.a, d.b] { ends[key(p), default: []].append(i) } }
    var used = Set<Int>()
    var rails: [GrateRail] = [], supports: [GrateSupport] = []
    func chainFrom(_ start: Int) -> (pts: [D2], list: [Drop]) {
        // Walk from an edge, extending at both ends.
        used.insert(start)
        var list = [drops[start]]
        var pts = [drops[start].a, drops[start].b]
        for forward in [true, false] {
            while true {
                let endPt = forward ? pts[pts.count - 1] : pts[0]
                guard let next = (ends[key(endPt)] ?? []).first(where: { !used.contains($0) }) else { break }
                used.insert(next)
                let d = drops[next]
                let other = key(d.a) == key(endPt) ? d.b : d.a
                if forward { pts.append(other); list.append(d) } else { pts.insert(other, at: 0); list.insert(d, at: 0) }
            }
        }
        return (pts, list)
    }
    // Start chains at open ends (degree 1) first so a chain is never split in its middle.
    func deg(_ k: Int) -> Int { min(ends[key(drops[k].a)]!.count, ends[key(drops[k].b)]!.count) }
    // A stable sort, as JavaScript's: equal degrees keep their order.
    let order = drops.indices.map { ($0, deg($0)) }.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }.map { $0.0 }
    for i in order {
        if used.contains(i) { continue }
        let (pts, list) = chainFrom(i)
        // Ends stop short of whatever the chain runs into (a wall corner, a landing's edge).
        rails.append(GrateRail(y: list[0].y, points: trimEnds(offsetPolyline(pts, list.map { $0.n }, RAIL.inset), 0.12)))
        // Columns at every chain vertex and along long spans, just inside the stringer.
        let bottom = list.map { $0.belowFloor ?? $0.y - 1 }.min()! - 0.6
        let col = offsetPolyline(pts, list.map { $0.n }, 0.1)
        for k in col.indices {
            supports.append(GrateSupport(x: col[k][0], z: col[k][1], top: list[0].y - GRATE.stringerD, bottom: bottom))
            if k + 1 < col.count {
                let l = hypot(col[k + 1][0] - col[k][0], col[k + 1][1] - col[k][1])
                let n = Int((l / SUPPORT_SPAN).rounded(.up))
                var m = 1
                while m < n {
                    let t = Double(m) / Double(n)
                    supports.append(GrateSupport(x: col[k][0] + (col[k + 1][0] - col[k][0]) * t, z: col[k][1] + (col[k + 1][1] - col[k][1]) * t, top: list[0].y - GRATE.stringerD, bottom: bottom))
                    m += 1
                }
            }
        }
    }
    return WalkwayPlan(sectors: sectors, rails: rails, beams: beams, supports: supports)
}

/// Polyline `pts` moved by `d` along per-segment normals `ns` (mitred, the mitre capped at 3d).
func offsetPolyline(_ pts: [D2], _ ns: [D2], _ d: Double) -> [D2] {
    var out: [D2] = []
    for i in pts.indices {
        let n0 = ns[max(0, i - 1)], n1 = ns[min(ns.count - 1, i)]
        var mx = n0[0] + n1[0], mz = n0[1] + n1[1]
        let ml = hypot(mx, mz)
        if ml < 1e-6 { mx = n1[0]; mz = n1[1] } else { mx /= ml; mz /= ml }
        let cosv = mx * n1[0] + mz * n1[1]
        let len = min(d / max(cosv, 1e-3), 3 * d)
        out.append(D2(pts[i][0] + mx * len, pts[i][1] + mz * len))
    }
    return out
}

/// `pts` with both ends pulled `d` back along the line.
func trimEnds(_ pts: [D2], _ d: Double) -> [D2] {
    var out = pts
    func pull(_ i: Int, _ j: Int) {
        let dx = pts[j][0] - pts[i][0], dz = pts[j][1] - pts[i][1], l = hypot(dx, dz)
        if l > 3 * d { out[i][0] += (dx / l) * d; out[i][1] += (dz / l) * d }
    }
    pull(0, 1)
    pull(pts.count - 1, pts.count - 2)
    return out
}

/// Posts along a polyline: at every vertex and evenly between, at most `spacing` apart.
func postPoints(_ points: [D2], _ spacing: Double = RAIL.spacing) -> [D2] {
    var out = [points[0]]
    for i in 1..<max(points.count, 1) {
        let x0 = points[i - 1][0], z0 = points[i - 1][1], x1 = points[i][0], z1 = points[i][1]
        let n = max(1, Int((hypot(x1 - x0, z1 - z0) / spacing).rounded(.up)))
        for k in 1...n { out.append(D2(x0 + ((x1 - x0) * Double(k)) / Double(n), z0 + ((z1 - z0) * Double(k)) / Double(n))) }
    }
    return out
}

/// Bars parallel to `dir` at `pitch` across polygon `poly` ([x, z] points), anchored at the polygon's first
/// vertex. Each is clipped to the polygon (even-odd, so concave outlines work) and shortened by `trim` at
/// both ends. Returns [[x0, z0, x1, z1], ...].
func barSegments(_ poly: [D2], _ dir: D2, _ pitch: Double, _ trim: Double = 0) -> [D4] {
    let dx = dir[0], dz = dir[1]
    let px = -dz, pz = dx // across the bars
    let o = poly[0]
    var lo = Double.infinity, hi = -Double.infinity
    for p in poly { let s = (p[0] - o[0]) * px + (p[1] - o[1]) * pz; lo = min(lo, s); hi = max(hi, s) }
    var out: [D4] = []
    var k = (lo / pitch + 0.5).rounded(.up)
    while (k - 0.5) * pitch < hi {
        defer { k += 1 }
        let s = (k - 0.5) * pitch // offset across: bars sit half a pitch in from the anchor
        if s <= lo || s >= hi { continue }
        var ts: [Double] = []
        for i in poly.indices {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let sa = (a[0] - o[0]) * px + (a[1] - o[1]) * pz - s, sb = (b[0] - o[0]) * px + (b[1] - o[1]) * pz - s
            if (sa > 0) == (sb > 0) { continue }
            let t = sa / (sa - sb)
            let x = a[0] + (b[0] - a[0]) * t, z = a[1] + (b[1] - a[1]) * t
            ts.append((x - o[0]) * dx + (z - o[1]) * dz)
        }
        ts.sort()
        var i = 0
        while i + 1 < ts.count {
            defer { i += 2 }
            let t0 = ts[i] + trim, t1 = ts[i + 1] - trim
            if t1 - t0 < 0.01 { continue }
            let bx = o[0] + px * s, bz = o[1] + pz * s
            out.append(D4(bx + dx * t0, bz + dz * t0, bx + dx * t1, bz + dz * t1))
        }
    }
    return out
}
