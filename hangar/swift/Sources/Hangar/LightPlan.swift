import Foundation

// Hangar — Light plan: which fixtures flicker or are dead this seed, which lights are live near the camera,
// and where the red emergency light comes from. Pure: no Metal (Lights.swift turns the plan into lights).
// As the web version's lightplan.js.
//
// Fixtures come from Level.fixtures (metres, kinds strip | lamp | emergency). The plan keeps every field of a
// fixture and adds { flicker: nil | { rate, depth, phase }, dead }. A "room" here is a connected run of
// sectors that are not corridors, doors or window sills (each of those is its own room), so the start
// platform and its pit are one room and the armour room through the corridor is another.

let FLICKER_SHARE = 1.0 / 12 // about 1 lamp in 12 flickers
let DEAD_SHARE = 1.0 / 20 // about 1 in 20 is dead
let DEAD_SPACING = 8.0 // metres: never two dead lights this close (no dark run along a corridor)
private let BEACON_ROOM_SPACING = 6.0 // metres between battery beacons in one room
private let BEACON_SPACING = 4.0 // metres between any two beacons

private let SPLIT: Set<String> = ["corridor", "door", "window"]

/// A plan point rounded as the JavaScript's `toFixed(digits)` key strings round it, for matching shared
/// polygon edges between sectors.
struct PtKey: Hashable {
    let x: Int, z: Int
    init(_ p: D2, scale: Double = 1e4) { x = Int((p[0] * scale).rounded()); z = Int((p[1] * scale).rounded()) }
}

/// A directed polygon edge a→b by rounded end points (the JavaScript's "a>b" keys).
struct EdgeKey: Hashable {
    let a: PtKey, b: PtKey
    init(_ a: D2, _ b: D2, scale: Double = 1e4) { self.a = PtKey(a, scale: scale); self.b = PtKey(b, scale: scale) }
}

/// A point with a height, for `pickNearest`'s default distance.
protocol PlanPoint {
    var x: Double { get }
    var y: Double { get }
    var z: Double { get }
}

extension Fixture: PlanPoint {}

/// How a failing tube stutters (see `flickerAt`).
struct Flicker: Equatable {
    var rate: Double, depth: Double, phase: Double
}

/// [sectorId: roomIndex]: sectors joined across shared edges, except through corridors, doors and sills.
func lightRooms(_ level: Level) -> [String: Int] {
    let sectors = level.sectors
    var parent = Array(sectors.indices)
    func find(_ i0: Int) -> Int {
        var i = i0
        while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
        return i
    }
    func split(_ s: Sector) -> Bool { !s.tags.isDisjoint(with: SPLIT) }
    var owner: [EdgeKey: Int] = [:]
    for (i, s) in sectors.enumerated() { for (k, a) in s.poly.enumerated() { owner[EdgeKey(a, s.poly[(k + 1) % s.poly.count])] = i } }
    for (i, s) in sectors.enumerated() {
        for (k, a) in s.poly.enumerated() {
            guard let j = owner[EdgeKey(s.poly[(k + 1) % s.poly.count], a)], !split(s), !split(sectors[j]) else { continue }
            let ri = find(i), rj = find(j)
            if ri != rj { parent[max(ri, rj)] = min(ri, rj) }
        }
    }
    var out: [String: Int] = [:]
    for (i, s) in sectors.enumerated() { out[s.id] = find(i) }
    return out
}

/// Level.fixtures (copies) with { sector, room, start, keepLit }: `start` for the start room, `keepLit` for the
/// start room and every room a window or view poi stands in (those must always be lit).
func annotateFixtures(_ level: Level) -> [Fixture] {
    let rooms = lightRooms(level)
    func roomAt(_ x: Double, _ z: Double) -> Int? { sectorAt(level, x, z).flatMap { rooms[$0.id] } }
    let startRoom = roomAt(level.start.x, level.start.z)
    var kept: Set<Int?> = [startRoom]
    for p in level.pois where p.kind == "window" || p.kind == "view" { kept.insert(roomAt(p.x, p.z)) }
    return level.fixtures.map { f in
        let s = sectorAt(level, f.x, f.z)
        let room = s.flatMap { rooms[$0.id] } ?? -1
        let o = f.copy()
        o.sector = s?.id; o.room = room; o.start = room == startRoom; o.keepLit = kept.contains(room)
        return o
    }
}

private func shuffled(_ list: [Int], _ rng: Rng) -> [Int] {
    var a = list
    var i = a.count - 1
    while i > 0 {
        let j = Int((rng.next() * Double(i + 1)).rounded(.down))
        a.swapAt(i, j)
        i -= 1
    }
    return a
}

/// JavaScript's Math.round (halves round up).
@inline(__always) func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }

/// The seed's lighting state: a fixed share of the main fixtures (strips and lamps) flicker, a smaller share
/// are dead. Dead lights avoid kept-lit rooms and keep DEAD_SPACING apart; the start room never flickers;
/// emergency fixtures are always sound. Counts are the shares rounded, so every seed reads the same.
func planLights(_ fixtures: [Fixture], _ rng: Rng) -> [Fixture] {
    let mains = fixtures.indices.filter { fixtures[$0].kind != "emergency" }
    let nDead = Int(jsRound(Double(mains.count) * DEAD_SHARE))
    let nFlicker = Int(jsRound(Double(mains.count) * FLICKER_SHARE))
    var dead: [Int] = []
    for i in shuffled(mains.filter { !fixtures[$0].keepLit }, rng.fork("dead")) {
        if dead.count >= nDead { break }
        let f = fixtures[i]
        if dead.contains(where: { hypot(fixtures[$0].x - f.x, fixtures[$0].z - f.z) < DEAD_SPACING }) { continue }
        dead.append(i)
    }
    let fr = rng.fork("flicker")
    var flicker: [Int: Flicker] = [:]
    for i in shuffled(mains.filter { !dead.contains($0) && !fixtures[$0].start }, fr) {
        if flicker.count >= nFlicker { break }
        let rate = fr.range(0.2, 0.45), depth = fr.range(0.6, 0.95), phase = fr.range(0, 1000)
        flicker[i] = Flicker(rate: rate, depth: depth, phase: phase)
    }
    return fixtures.enumerated().map { i, f in
        let o = f.copy()
        o.flicker = flicker[i]; o.dead = dead.contains(i)
        return o
    }
}

private func dist(_ a: PlanPoint, _ b: D3) -> Double { hypot3(a.x - b.x, a.y - b.y, a.z - b.z) }

/// Indices of the `n` points nearest `cam` that pass `keep`, nearest first (by `score`).
func pickNearest<T>(_ points: [T], _ n: Int, keep: (T, Int) -> Bool = { _, _ in true }, score: (T) -> Double) -> [Int] {
    var out: [(Double, Int)] = []
    for (i, p) in points.enumerated() where keep(p, i) { out.append((score(p), i)) }
    out.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
    return out.prefix(max(0, n)).map { $0.1 }
}

/// Indices of the `n` points nearest `cam` (by distance) that pass `keep`, nearest first.
func pickNearest<T: PlanPoint>(_ points: [T], _ cam: D3, _ n: Int, keep: (T, Int) -> Bool = { _, _ in true }) -> [Int] {
    pickNearest(points, n, keep: keep, score: { dist($0, cam) })
}

/// The `n` live lamps whose shadows matter most: nearest first, and with a view direction `camDir` a lamp in
/// front counts as up to 30% nearer and one behind as up to 30% farther (a lamp overhead or just behind still
/// throws shadows forward into view, so behind is a penalty, not a cut).
func pickShadowCasters(_ lights: [Fixture], _ camPos: D3, _ n: Int, _ camDir: D3? = nil) -> [Int] {
    var fx = 0.0, fz = 0.0
    if let camDir {
        let l = hypot(camDir.x, camDir.z)
        if l > 1e-6 { fx = camDir.x / l; fz = camDir.z / l }
    }
    return pickNearest(lights, n, keep: { f, _ in f.kind == "lamp" && !f.dead }, score: { f in
        let d = dist(f, camPos)
        let hx = f.x - camPos.x, hz = f.z - camPos.z, h = hypot(hx, hz)
        let c = h > 1e-6 ? (hx * fx + hz * fz) / h : 0
        return d * (1 - 0.3 * c)
    })
}

/// One of a fixed pool of live lights: which wanted id it holds (nil = free) and its eased weight.
final class LightSlot {
    var id: Int?
    var w: Double
    init(id: Int? = nil, w: Double = 0) { self.id = id; self.w = w }
}

/// A fixed pool of live lights following a changing wish list (nearest first). Each slot { id, w } eases its
/// weight w up while its id is wanted and down when it is not; only a slot that has faded to 0 is freed and
/// given the next wanted id that no slot holds. So lights never pop, and the pool size (and so the shader's
/// light count) never changes.
@discardableResult func updateSlots(_ slots: [LightSlot], _ desired: [Int], _ dt: Double, _ fade: Double) -> [LightSlot] {
    var want: [Int] = []
    var set = Set<Int>()
    for id in desired where set.insert(id).inserted { want.append(id) }
    let step = fade > 0 ? dt / fade : 1
    for s in slots {
        guard let id = s.id else { continue }
        s.w = set.contains(id) ? min(1, s.w + step) : max(0, s.w - step)
        if s.w >= 1 - 1e-6 { s.w = 1 }
        if s.w <= 1e-6 { s.w = 0; if !set.contains(id) { s.id = nil } }
    }
    var held = Set(slots.compactMap { $0.id })
    for id in want {
        if held.contains(id) { continue }
        guard let free = slots.first(where: { $0.id == nil }) else { break }
        free.id = id; free.w = min(1, step); held.insert(id)
    }
    return slots
}

private func hash01(_ n: Double) -> Double {
    // `n | 0`: the integer, wrapped to 32 bits.
    let n32 = UInt32(truncatingIfNeeded: Int(n))
    var t = (n32 &* 0x9E37_79B1) &+ 0x6D2B_79F5
    t = (t ^ (t >> 15)) &* (t | 1)
    t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
    return Double(t ^ (t >> 14)) / 4_294_967_296
}

/// Brightness multiplier of a flickering tube at time t (s). A failing fluorescent is lit most of the time and
/// now and then stutters: in about 70% of the 1/rate-second cells a burst of 0.25 to 0.7 s drops it by up to
/// `depth` in a ragged on/off pattern at ~14 Hz (a starter retrying), then it holds steady again.
func flickerAt(_ fl: Flicker?, _ t: Double) -> Double {
    guard let fl else { return 1 }
    let x = t * fl.rate + fl.phase
    let cell = x.rounded(.down)
    if hash01(cell * 3) > 0.7 { return 1 }
    let start = hash01(cell * 3 + 1) * 0.6 // cell units
    let len = (0.25 + 0.45 * hash01(cell * 3 + 2)) * fl.rate // seconds -> cell units
    let u = x - cell - start
    if u < 0 || u > len { return 1 }
    let s = hash01((t * 14).rounded(.down) + cell * 7919)
    let drop = s < 0.45 ? 1 : s < 0.7 ? 0.5 : 0
    return 1 - fl.depth * drop
}

/// A source of red light under Emergency Power: `source` "fixture" or "beacon".
struct EmergencyPoint: PlanPoint {
    var x: Double, y: Double, z: Double
    var room: Int
    var sector: String?
    var source: String
}

/// Where red light comes from under Emergency Power: every emergency fixture, plus a battery beacon (a small
/// red lamp in the housing) at main fixtures so every room with lights has red light too, spaced so a room
/// gets one every BEACON_ROOM_SPACING m. A strip's beacon sits just past its end, a lamp's on its cable.
func emergencyPoints(_ plan: [Fixture]) -> [EmergencyPoint] {
    var pts = plan.filter { $0.kind == "emergency" }.map { EmergencyPoint(x: $0.x, y: $0.y, z: $0.z, room: $0.room, sector: $0.sector, source: "fixture") }
    func at(_ f: Fixture) -> D3 {
        if f.kind == "strip", let dir = f.dir {
            var h = hypot(dir[0], dir[2])
            if h == 0 { h = 1 }
            let off = (f.len ?? 0) / 2 + 0.25
            return D3(f.x + (dir[0] / h) * off, f.y + 0.04, f.z + (dir[2] / h) * off)
        }
        return D3(f.x, f.y + 0.3, f.z)
    }
    for f in plan {
        if f.kind == "emergency" { continue }
        let p = at(f)
        if pts.contains(where: { $0.room == f.room && hypot($0.x - p.x, $0.z - p.z) < BEACON_ROOM_SPACING }) { continue }
        if pts.contains(where: { $0.source == "beacon" && hypot($0.x - p.x, $0.z - p.z) < BEACON_SPACING }) { continue }
        pts.append(EmergencyPoint(x: p.x, y: p.y, z: p.z, room: f.room, sector: f.sector, source: "beacon"))
    }
    return pts
}
