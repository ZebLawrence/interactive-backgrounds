import Foundation
import simd

// Hangar — Level loader, as the web version's level.js. Pure: no Metal.
//
// Input (`e1m1.json`) is in Doom units on the map plane: x east, y north, plus heights.
// Output is in metres in three.js axes: x east, y up, z south (so north is -z).
//
// Polygons come out counter-clockwise *seen from above* (looking down -y with north at the top
// of the screen), which is the same winding as CCW in the Doom (x, y) plane. `signedArea` is
// positive for that winding. A wall `{ a, b }` keeps the winding of its `front` sector's polygon,
// so `front`'s interior lies to the left of a→b seen from above, and the face looks into `front`.
//
// The pure modules (the level, the nav graph, the walker and every *plan) work in doubles, as the web
// version does, so their numbers match its tests; the renderer converts to Float at its edge.
// A plan point `[x, z]` is a `D2` (`p[0]` = x, `p[1]` = z, as in the JavaScript); `[x, y, z]` is a `D3`.

typealias D2 = SIMD2<Double>
typealias D3 = SIMD3<Double>

extension SIMD2 where Scalar == Double {
    var f: V2 { V2(Float(x), Float(y)) }
}

extension SIMD3 where Scalar == Double {
    var f: V3 { V3(Float(x), Float(y), Float(z)) }
}

@inline(__always) func hypot3(_ x: Double, _ y: Double, _ z: Double) -> Double { (x * x + y * y + z * z).squareRoot() }

private let DOOM_EYE = 56.0 // Doom units: a default look height above the floor (1.7 m at 0.03)

/// A sector: a polygon of floor with one floor height and one ceiling height. A class, because doors and the
/// lift move `ceil` / `floor` as they work, and the planners hang their own notes on it.
final class Sector {
    let id: String
    var poly: [D2]
    var floor: Double
    var ceil: Double
    let tags: Set<String>
    let light: Double
    /// The tags in the order the level file lists them (a JavaScript Set keeps insertion order).
    let tagList: [String]

    init(id: String, poly: [D2], floor: Double, ceil: Double, tags: [String], light: Double) {
        self.id = id; self.poly = poly; self.floor = floor; self.ceil = ceil
        self.tags = Set(tags); self.tagList = tags; self.light = light
    }

    /// The first `mat:` tag (the whole tag, e.g. "mat:steel"), as `[...s.tags].find((t) => t.startsWith('mat:'))`.
    var matTag: String? { tagList.first { $0.hasPrefix("mat:") } }
    func has(_ tag: String) -> Bool { tags.contains(tag) }
}

/// `kind`: "solid", "lower", "upper" or "window".
final class Wall {
    let a: D2, b: D2
    let front: String
    let back: String?
    var bottom: Double, top: Double
    let kind: String

    init(a: D2, b: D2, front: String, back: String?, bottom: Double, top: Double, kind: String) {
        self.a = a; self.b = b; self.front = front; self.back = back; self.bottom = bottom; self.top = top; self.kind = kind
    }
}

struct LevelStart { var x: Double, z: Double, yaw: Double }

final class Poi {
    let id: String, kind: String
    let x: Double, z: Double
    let look: D3
    init(id: String, kind: String, x: Double, z: Double, look: D3) { self.id = id; self.kind = kind; self.x = x; self.z = z; self.look = look }
}

/// A light fixture from the level file: `kind` "strip" or "lamp". The planners annotate it (see lightplan).
final class Fixture {
    let kind: String
    let x: Double, y: Double, z: Double
    var dir: D3?
    var len: Double?
    // + annotations (each added by the module that sets it)
    // lightplan.annotateFixtures: the sector and room the fixture hangs in (`room` -1 outside every sector),
    // `start` for the start room, `keepLit` for rooms that must always be lit.
    var sector: String?
    var room = -1
    var start = false
    var keepLit = false
    // lightplan.planLights: this seed's quirks.
    var flicker: Flicker?
    var dead = false

    /// A copy with every field and annotation (the JavaScript's `{ ...f }`).
    func copy() -> Fixture {
        let o = Fixture(kind: kind, x: x, y: y, z: z, dir: dir, len: len)
        o.sector = sector; o.room = room; o.start = start; o.keepLit = keepLit; o.flicker = flicker; o.dead = dead
        return o
    }

    init(kind: String, x: Double, y: Double, z: Double, dir: D3? = nil, len: Double? = nil) {
        self.kind = kind; self.x = x; self.y = y; self.z = z; self.dir = dir; self.len = len
    }
}

struct DoorDef { let sector: String; let openCeil: Double }
struct LiftDef { let sector: String; let low: Double; let high: Double }

final class Level {
    let unit: Double
    let sectors: [Sector]
    let byId: [String: Sector]
    let walls: [Wall]
    let doors: [DoorDef]
    let lifts: [LiftDef]
    let start: LevelStart
    let pois: [Poi]
    let fixtures: [Fixture]
    /// navgraph's blocking wall segments, cached per headroom (the JavaScript's WeakMap keyed by the level).
    var blockCache: [Double: NavBlockers] = [:]

    init(unit: Double, sectors: [Sector], walls: [Wall], doors: [DoorDef], lifts: [LiftDef], start: LevelStart, pois: [Poi], fixtures: [Fixture]) {
        self.unit = unit; self.sectors = sectors; self.walls = walls; self.doors = doors; self.lifts = lifts
        self.start = start; self.pois = pois; self.fixtures = fixtures
        byId = Dictionary(uniqueKeysWithValues: sectors.map { ($0.id, $0) })
    }
}

/// Signed area in m² of an [x, z] polygon; positive when CCW seen from above (north = -z).
func signedArea(_ poly: [D2]) -> Double {
    var s = 0.0
    for i in poly.indices {
        let p1 = poly[i], p2 = poly[(i + 1) % poly.count]
        s += p2[0] * p1[1] - p1[0] * p2[1] // x·(-z) cross product, i.e. the Doom-plane shoelace
    }
    return s / 2
}

private func doomArea(_ poly: [D2]) -> Double {
    var s = 0.0
    for i in poly.indices {
        let p1 = poly[i], p2 = poly[(i + 1) % poly.count]
        s += p1[0] * p2[1] - p2[0] * p1[1]
    }
    return s / 2
}

/// Even-odd test: is (x, z) inside the [x, z] polygon `poly`?
func insidePoly(_ poly: [D2], _ x: Double, _ z: Double) -> Bool {
    var c = false
    var j = poly.count - 1
    for i in poly.indices {
        let xi = poly[i][0], zi = poly[i][1], xj = poly[j][0], zj = poly[j][1]
        if (zi > z) != (zj > z) && x < ((xj - xi) * (z - zi)) / (zj - zi) + xi { c.toggle() }
        j = i
    }
    return c
}

/// The sector whose polygon contains (x, z) in metres, or nil.
func sectorAt(_ level: Level, _ x: Double, _ z: Double) -> Sector? {
    for s in level.sectors where insidePoly(s.poly, x, z) { return s }
    return nil
}

/// Turn the Doom-unit JSON (`e1m1.json`, parsed by JSONSerialization) into metres, CCW polygons and a wall list.
func loadLevel(_ json: [String: Any]) -> Level {
    func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
    func pts(_ v: Any?) -> [D2] { ((v as? [[Any]]) ?? []).map { D2(num($0[0])!, num($0[1])!) } }
    let u = num(json["unit"]) ?? 0.03
    let P = { (p: D2) -> D2 in D2(p[0] * u, -p[1] * u) }

    // Polygons in Doom units, CCW, so edges can be matched on exact integer coordinates.
    let raw = (json["sectors"] as? [[String: Any]]) ?? []
    let src: [[D2]] = raw.map { s in
        let poly = pts(s["poly"])
        return doomArea(poly) < 0 ? poly.reversed() : poly
    }

    let sectors: [Sector] = zip(raw, src).map { s, poly in
        Sector(id: s["id"] as! String, poly: poly.map(P), floor: num(s["floor"])! * u, ceil: num(s["ceil"])! * u,
               tags: (s["tags"] as? [String]) ?? [], light: num(s["light"]) ?? 160)
    }

    // Edge a→b of sector i, keyed by its Doom coordinates.
    func key(_ a: D2, _ b: D2) -> String { "\(Int(a[0])),\(Int(a[1]))>\(Int(b[0])),\(Int(b[1]))" }
    var owner: [String: Int] = [:]
    for (i, poly) in src.enumerated() {
        for (k, a) in poly.enumerated() { owner[key(a, poly[(k + 1) % poly.count])] = i }
    }

    var walls: [Wall] = []
    for (i, poly) in src.enumerated() {
        let s = sectors[i]
        for (k, da) in poly.enumerated() {
            let db = poly[(k + 1) % poly.count]
            let a = P(da), b = P(db)
            guard let j = owner[key(db, da)] else {
                walls.append(Wall(a: a, b: b, front: s.id, back: nil, bottom: s.floor, top: s.ceil, kind: "solid"))
                continue
            }
            if j < i { continue } // each shared edge is handled once, from the lower index
            let t = sectors[j]
            // Orientation helpers: the edge as seen from s (a→b) or from t (b→a).
            func facing(_ front: Sector) -> (D2, D2) { front === s ? (a, b) : (b, a) }
            if s.floor != t.floor {
                let (lo, hi) = s.floor < t.floor ? (s, t) : (t, s)
                let (fa, fb) = facing(lo)
                walls.append(Wall(a: fa, b: fb, front: lo.id, back: hi.id, bottom: lo.floor, top: hi.floor, kind: "lower"))
            }
            let bothSky = s.has("sky") && t.has("sky")
            if s.ceil != t.ceil && !bothSky {
                let (hi, lo) = s.ceil > t.ceil ? (s, t) : (t, s)
                let (fa, fb) = facing(hi)
                walls.append(Wall(a: fa, b: fb, front: hi.id, back: lo.id, bottom: lo.ceil, top: hi.ceil, kind: "upper"))
            }
            if s.has("window") || t.has("window") {
                let bottom = max(s.floor, t.floor), top = min(s.ceil, t.ceil)
                if top > bottom {
                    // Glass faces the room you look out of: the sector that is not the window sill.
                    let (front, back) = s.has("window") && !t.has("window") ? (t, s) : (s, t)
                    let (fa, fb) = facing(front)
                    walls.append(Wall(a: fa, b: fb, front: front.id, back: back.id, bottom: bottom, top: top, kind: "window"))
                }
            }
        }
    }

    func floorAt(_ x: Double, _ z: Double, _ fallback: Double) -> Double {
        for s in sectors where insidePoly(s.poly, x, z) { return s.floor }
        return fallback
    }

    let st = (json["start"] as? [String: Any]) ?? [:]
    let start = LevelStart(x: num(st["x"])! * u, z: -num(st["y"])! * u, yaw: ((num(st["angle"])! - 90) * Double.pi) / 180)

    let pois: [Poi] = ((json["pois"] as? [[String: Any]]) ?? []).map { p in
        let q = P(D2(num(p["x"])!, num(p["y"])!))
        let look = (p["look"] as! [Any]).map { num($0)! }
        let l = P(D2(look[0], look[1]))
        let ly = look.count > 2 ? look[2] * u : floorAt(l[0], l[1], floorAt(q[0], q[1], 0)) + DOOM_EYE * u
        return Poi(id: p["id"] as! String, kind: p["kind"] as! String, x: q[0], z: q[1], look: D3(l[0], ly, l[1]))
    }

    let fixtures: [Fixture] = ((json["fixtures"] as? [[String: Any]]) ?? []).map { f in
        let out = Fixture(kind: f["kind"] as! String, x: num(f["x"])! * u, y: num(f["z"])! * u, z: -num(f["y"])! * u)
        if let d = (f["dir"] as? [Any])?.map({ num($0)! }) {
            let dx = d[0], dy = d.count > 2 ? d[2] : 0, dz = -d[1]
            var n = hypot3(dx, dy, dz)
            if n == 0 { n = 1 }
            out.dir = D3(dx / n, dy / n, dz / n)
        }
        if let len = num(f["len"]) { out.len = len * u }
        return out
    }

    return Level(
        unit: u, sectors: sectors, walls: walls,
        doors: ((json["doors"] as? [[String: Any]]) ?? []).map { DoorDef(sector: $0["sector"] as! String, openCeil: num($0["openCeil"])! * u) },
        lifts: ((json["lifts"] as? [[String: Any]]) ?? []).map { LiftDef(sector: $0["sector"] as! String, low: num($0["low"])! * u, high: num($0["high"])! * u) },
        start: start, pois: pois, fixtures: fixtures)
}

/// The level from a JSON file on disk.
func loadLevel(url: URL) -> Level? {
    guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return loadLevel(json)
}

let LEVEL_TILE = 2.0 // metres per texture tile (Ruling R3); materials rescale via the map's repeat

/// One wall as a quad (see `wallQuads`).
struct WallQuad {
    var corners: [D3] // a-bottom, b-bottom, b-top, a-top
    var uv: [D2]
    var normal: D3
    var mat: String
    var sector: String
    var kind: String
    var back: String?
}

/// One quad per wall. corners run a-bottom, b-bottom, b-top, a-top; the normal is horizontal and
/// points into the `front` sector. u = distance along the wall / tile, v = world height / tile, so
/// panel rows line up from wall to wall. `mat` is the front sector's material name, or 'window'.
func wallQuads(_ level: Level, _ tile: Double = LEVEL_TILE) -> [WallQuad] {
    level.walls.map { w in
        let front = level.byId[w.front]!
        let ax = w.a[0], az = w.a[1], bx = w.b[0], bz = w.b[1]
        var len = hypot(bx - ax, bz - az)
        if len == 0 { len = 1 }
        let normal = D3((bz - az) / len, 0, -(bx - ax) / len)
        let matTag = front.matTag
        if matTag == nil && w.kind != "window" { fatalError("Hangar: wallQuads: sector \"\(front.id)\" has no mat: tag") }
        let mat = w.kind == "window" ? "window" : String(matTag!.dropFirst(4))
        let v0 = w.bottom / tile, v1 = w.top / tile, u1 = len / tile
        return WallQuad(corners: [D3(ax, w.bottom, az), D3(bx, w.bottom, bz), D3(bx, w.top, bz), D3(ax, w.top, az)],
                        uv: [D2(0, v0), D2(u1, v0), D2(u1, v1), D2(0, v1)],
                        normal: normal, mat: mat, sector: w.front, kind: w.kind, back: w.back)
    }
}
