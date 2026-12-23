import Foundation

// Hangar — Material plan: which scanned material each sector's floor, walls and ceiling wear. Pure: no Metal.
// As the web version's materialplan.js.
//
// The level tags each sector with a material family (mat:concrete, mat:steel, ...). A family has several
// scanned variants (cracked, stained or painted concrete; plate or brushed steel), so per seed each *room*
// picks one variant for its floor, one for its walls and one for its ceiling. A room here is a connected run
// of sectors of the same family (a flight of tunnel steps is one room), so a room is never a patchwork,
// while the next room along may differ. Variant names are manifest tags without the `mat:` prefix.

/// [variant, weight] lists for a family's surfaces.
struct VariantSet {
    var floor: [(String, Double)], wall: [(String, Double)], ceil: [(String, Double)]
}

// [variant, weight] lists per family and surface. Families not listed wear their own tag everywhere.
// Concrete Wall 006 (concrete-stained) is a cast wall with form-tie holes in rows, so it never goes on a
// floor. Grate risers and ceilings are steel (a grating texture standing on edge reads as a mistake). Grate
// floors are all walkways, drawn as real bars by Grate.swift: 'grate' there only names their greybox.
let VARIANTS: [String: VariantSet] = [
    "concrete": VariantSet(
        floor: [("concrete", 0.5), ("concrete-cracked", 0.5)],
        wall: [("concrete-painted", 0.4), ("concrete-stained", 0.35), ("concrete", 0.25)],
        ceil: [("concrete-stained", 0.5), ("concrete-painted", 0.5)]),
    "steel": VariantSet(
        floor: [("steel", 1)],
        wall: [("steel", 0.7), ("steel-brushed", 0.3)],
        ceil: [("steel", 1)]),
    "panel-brown": VariantSet(
        floor: [("panel-brown", 0.5), ("concrete", 0.25), ("concrete-cracked", 0.25)],
        wall: [("panel-brown", 1)],
        ceil: [("panel-brown", 0.5), ("concrete-painted", 0.5)]),
    "grate": VariantSet(floor: [("grate", 1)], wall: [("steel", 1)], ceil: [("steel", 1)]),
    "computer": VariantSet(floor: [("computer", 1)], wall: [("computer", 1)], ceil: [("steel", 1)]),
]
// Door frames lean to brushed steel: jambs are the polished, handled metal of a base.
private let DOOR_WALL: [(String, Double)] = [("steel-brushed", 0.6), ("steel", 0.4)]

func familyOf(_ sector: Sector) -> String {
    guard let t = sector.matTag else { fatalError("Hangar: materialplan: sector \"\(sector.id)\" has no mat: tag") }
    return String(t.dropFirst(4))
}

/// Connected runs of same-family sectors that share an edge. Returns [sectorId: roomIndex].
func sectorRooms(_ level: Level) -> [String: Int] {
    let sectors = level.sectors
    var parent = Array(sectors.indices)
    func find(_ i0: Int) -> Int {
        var i = i0
        while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
        return i
    }
    var edgeOwner: [EdgeKey: Int] = [:]
    for (i, s) in sectors.enumerated() { for (k, a) in s.poly.enumerated() { edgeOwner[EdgeKey(a, s.poly[(k + 1) % s.poly.count])] = i } }
    for (i, s) in sectors.enumerated() {
        for (k, a) in s.poly.enumerated() {
            guard let j = edgeOwner[EdgeKey(s.poly[(k + 1) % s.poly.count], a)], familyOf(sectors[j]) == familyOf(s) else { continue }
            let ri = find(i), rj = find(j)
            if ri != rj { parent[max(ri, rj)] = min(ri, rj) }
        }
    }
    var out: [String: Int] = [:]
    for (i, s) in sectors.enumerated() { out[s.id] = find(i) }
    return out
}

private func weighted(_ list: [(String, Double)], _ rng: Rng) -> String {
    let total = list.reduce(0.0) { $0 + $1.1 }
    var r = rng.next() * total
    for (v, w) in list { r -= w; if r < 0 { return v } }
    return list[list.count - 1].0
}

/// The variant names a sector's surfaces wear.
struct SurfaceMaterials: Equatable {
    var floor: String, wall: String, ceil: String
}

/// [sectorId: { floor, wall, ceil }] of variant names. Deterministic for a given rng; rooms draw in
/// sector order, three draws each (and one for a door's walls), so adding a family later does not reshuffle
/// the others' rooms.
func planMaterials(_ level: Level, _ rng: Rng) -> [String: SurfaceMaterials] {
    let rooms = sectorRooms(level)
    var byRoom: [Int: (floor: String, wall: String, ceil: String, doorWall: String)] = [:]
    var plan: [String: SurfaceMaterials] = [:]
    for s in level.sectors {
        let fam = familyOf(s), room = rooms[s.id]!
        if byRoom[room] == nil {
            let v = VARIANTS[fam]
            let own = [(fam, 1.0)]
            let floor = weighted(v?.floor ?? own, rng), wall = weighted(v?.wall ?? own, rng), ceil = weighted(v?.ceil ?? own, rng)
            let doorWall = weighted(fam == "steel" ? DOOR_WALL : own, rng)
            byRoom[room] = (floor, wall, ceil, doorWall)
        }
        let r = byRoom[room]!
        plan[s.id] = SurfaceMaterials(floor: r.floor, wall: s.tags.contains("door") ? r.doorWall : r.wall, ceil: r.ceil)
    }
    return plan
}

/// A uv jitter: `rot` quarter turns, then an offset.
struct UvJitter: Equatable {
    var rot: Int, du: Double, dv: Double
}

struct SurfaceJitter: Equatable {
    var floor: UvJitter, wall: UvJitter, ceil: UvJitter
}

/// [sectorId: { floor, wall, ceil }] of uv jitters { rot, du, dv }, one per room and surface, so a room's
/// floor and the next room's floor (and every wall) start the scan at a different place and, on floors and
/// ceilings, at a different quarter turn: the same 1-2 m tile never lines up from surface to surface. Walls are
/// never rotated (panels, streaks and grime run with gravity). Offsets are in geometry uv units (2 m each).
func planUvJitter(_ level: Level, _ rng: Rng) -> [String: SurfaceJitter] {
    let rooms = sectorRooms(level)
    var byRoom: [Int: SurfaceJitter] = [:]
    func jitter(_ rotate: Bool) -> UvJitter {
        let rot = rotate ? Int((rng.next() * 4).rounded(.down)) : 0
        let du = rng.next(), dv = rng.next()
        return UvJitter(rot: rot, du: du, dv: dv)
    }
    var out: [String: SurfaceJitter] = [:]
    for s in level.sectors {
        let room = rooms[s.id]!
        if byRoom[room] == nil {
            let floor = jitter(true), wall = jitter(false), ceil = jitter(true)
            byRoom[room] = SurfaceJitter(floor: floor, wall: wall, ceil: ceil)
        }
        out[s.id] = byRoom[room]!
    }
    return out
}

/// Apply a jitter to a uv pair (quarter turns about the origin, then the offset).
func jitterUv(_ u: Double, _ v: Double, _ j: UvJitter) -> D2 {
    var a = u, b = v
    for _ in 0..<j.rot { (a, b) = (-b, a) }
    return D2(a + j.du, b + j.dv)
}
