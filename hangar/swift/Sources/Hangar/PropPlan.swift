import Foundation

// Hangar — Prop plan: where the door frames, wall switches and computer consoles go. Pure: no Metal
// (Doors.swift and Screens.swift turn the plan into meshes). As the web version's propplan.js.
//
// A door sector is a rectangle between two portals: `doorFrames` gives each one's axes (u along the
// opening, n through it), size and the room on either side. Switches sit on the room-side wall beside
// a door, consoles stand against the solid walls of the computer rooms. Units: metres, x east, z south.

let JAMB = 0.16 // frame jamb width in the opening (m)
let LINTEL = 0.14 // frame lintel height under the door's ceiling (m)
let FRAME_DEPTH = 0.18 // frame depth through the wall (m), centred on the portal plane
let SWITCH_OUT = 0.45 // switch centre beyond the opening's edge (m)
let SWITCH_Y = 1.3 // above the room floor (m)
let CONSOLE_W = 1.0 // one console unit's width along the wall (m)
let CONSOLE_GAP = 0.04
let CONSOLE_DEPTH = 0.24 // how far a console stands out from its wall: under the walker's 0.35 m clearance
private let CONSOLE_END = 0.9 // keep this far from a wall's ends (corners, doorways)
private let MAX_PER_WALL = 4
private let MAX_CONSOLES = 16
private let NO_SWITCH = ["corridor", "door", "window", "sky", "lift"]

/// The JavaScript's `key`: "x,z" to four decimals.
private func key(_ p: D2) -> String { String(format: "%.4f,%.4f", p[0], p[1]) }

/// (directed edge of a sector polygon) -> sector, for finding a polygon edge's neighbour.
private func edgeOwners(_ level: Level) -> [EdgeKey: Sector] {
    var owner: [EdgeKey: Sector] = [:]
    for s in level.sectors { for (i, a) in s.poly.enumerated() { owner[EdgeKey(a, s.poly[(i + 1) % s.poly.count])] = s } }
    return owner
}

/// One side of a door: `s` -1 or 1, and the room (sector id) just outside that face.
struct DoorSide {
    var s: Double
    var room: String?
}

/// A door's frame: c centre, u along the opening, n through it. The two portal faces lie at c ± n·depth/2;
/// side s's room is the sector just outside face s.
final class DoorFrame {
    let sector: String
    let floor: Double, ceil: Double, height: Double
    let c: D2, u: D2, n: D2
    let width: Double, depth: Double
    let sides: [DoorSide]

    init(sector: String, floor: Double, ceil: Double, height: Double, c: D2, u: D2, n: D2, width: Double, depth: Double, sides: [DoorSide]) {
        self.sector = sector; self.floor = floor; self.ceil = ceil; self.height = height
        self.c = c; self.u = u; self.n = n; self.width = width; self.depth = depth; self.sides = sides
    }
}

/// One entry per Level door (see `DoorFrame`).
func doorFrames(_ level: Level) -> [DoorFrame] {
    let owner = edgeOwners(level)
    var out: [DoorFrame] = []
    for d in level.doors {
        guard let s = level.byId[d.sector] else { continue }
        // The longest edge shared with another sector is a portal: it gives the axis along the opening.
        var best: (a: D2, b: D2, len: Double)? = nil
        for (i, a) in s.poly.enumerated() {
            let b = s.poly[(i + 1) % s.poly.count]
            let t = owner[EdgeKey(b, a)]
            let len = hypot(b[0] - a[0], b[1] - a[1])
            if t != nil && (best == nil || len > best!.len) { best = (a, b, len) }
        }
        guard let best else { continue }
        let u = D2((best.b[0] - best.a[0]) / best.len, (best.b[1] - best.a[1]) / best.len)
        let n = D2(-u[1], u[0])
        var u0 = Double.infinity, u1 = -Double.infinity, n0 = Double.infinity, n1 = -Double.infinity
        for p in s.poly {
            let pu = p[0] * u[0] + p[1] * u[1], pn = p[0] * n[0] + p[1] * n[1]
            u0 = min(u0, pu); u1 = max(u1, pu); n0 = min(n0, pn); n1 = max(n1, pn)
        }
        let cu = (u0 + u1) / 2, cn = (n0 + n1) / 2
        let c = D2(u[0] * cu + n[0] * cn, u[1] * cu + n[1] * cn)
        let depth = n1 - n0, width = u1 - u0
        let sides: [DoorSide] = [-1.0, 1.0].map { sg in
            let off = depth / 2 + 0.08
            let room = sectorAt(level, c[0] + n[0] * off * sg, c[1] + n[1] * off * sg)
            return DoorSide(s: sg, room: room != nil && room!.id != s.id ? room!.id : nil)
        }
        out.append(DoorFrame(sector: s.id, floor: s.floor, ceil: s.ceil, height: s.ceil - s.floor, c: c, u: u, n: n, width: width, depth: depth, sides: sides))
    }
    return out
}

/// Point at (along, across) in a door's frame: c + u·along + n·across.
func doorPoint(_ f: DoorFrame, _ along: Double, _ across: Double) -> D2 {
    D2(f.c[0] + f.u[0] * along + f.n[0] * across, f.c[1] + f.u[1] * along + f.n[1] * across)
}

private func sectorAt(_ level: Level, _ p: D2) -> Sector? { sectorAt(level, p[0], p[1]) }

/// Does the room's wall continue past the opening at `along` on side `side`? True when the point just in
/// front of the portal plane is in the room and the point just behind it is not (a wall, not more room).
func wallBeside(_ level: Level, _ f: DoorFrame, _ side: DoorSide, _ along: Double) -> Bool {
    let face = (f.depth / 2) * side.s
    let front = sectorAt(level, doorPoint(f, along, face + 0.06 * side.s))
    let back = sectorAt(level, doorPoint(f, along, face - 0.06 * side.s))
    return front != nil && front!.id == side.room && (back == nil || back!.id != side.room)
}

/// A wall switch: (nx, nz) is the wall's outward normal.
struct SwitchPlan {
    var id: String, door: String, room: String
    var x: Double, y: Double, z: Double
    var nx: Double, nz: Double
}

/// Wall switches: one per lit room that a door opens into, on the room-side wall beside the opening, at
/// SWITCH_Y above the room floor. `hasLights(sectorId)` (optional) skips rooms with nothing to switch.
func planSwitches(_ level: Level, _ frames: [DoorFrame]? = nil, _ hasLights: (String) -> Bool = { _ in true }) -> [SwitchPlan] {
    let frames = frames ?? doorFrames(level)
    var out: [SwitchPlan] = []
    var seen = Set<String>()
    for f in frames {
        for side in f.sides {
            guard let roomId = side.room, let room = level.byId[roomId] else { continue }
            if NO_SWITCH.contains(where: { room.tags.contains($0) }) || seen.contains(room.id) || !hasLights(room.id) { continue }
            let face = (f.depth / 2) * side.s
            let half = f.width / 2 + SWITCH_OUT
            func put(_ p: D2, _ nx: Double, _ nz: Double) {
                out.append(SwitchPlan(id: "switch-\(room.id)", door: f.sector, room: room.id, x: p[0], y: room.floor + SWITCH_Y, z: p[1], nx: nx, nz: nz))
                seen.insert(room.id)
            }
            for along in [half, -half] {
                if ![-0.1, 0, 0.1].allSatisfy({ wallBeside(level, f, side, along + $0) }) { continue }
                put(doorPoint(f, along, face), f.n[0] * side.s, f.n[1] * side.s)
                break
            }
            if seen.contains(room.id) { continue }
            // The opening ends a passage as wide as the door: the switch goes on the passage's side wall, a little
            // way into the room, facing across it.
            let across = face + side.s * (FRAME_DEPTH / 2 + SWITCH_OUT)
            for sg in [1.0, -1.0] {
                func inRoom(_ a: Double) -> Bool { sectorAt(level, doorPoint(f, a, across))?.id == room.id }
                let edge = sg * (f.width / 2)
                if !inRoom(edge - sg * 0.06) || inRoom(edge + sg * 0.06) { continue }
                if ![-0.1, 0.1].allSatisfy({ dk in
                    let a = across + dk * side.s
                    return sectorAt(level, doorPoint(f, edge - sg * 0.06, a))?.id == room.id && sectorAt(level, doorPoint(f, edge + sg * 0.06, a))?.id != room.id
                }) { continue }
                put(doorPoint(f, edge, across), -f.u[0] * sg, -f.u[1] * sg)
                break
            }
        }
    }
    return out
}

/// A console unit: (x, z) on the wall face, (nx, nz) pointing into the room; yaw turns a unit built facing +z
/// to face the room; `wall` names the wall it stands against.
struct ConsolePlan {
    var id: String, sector: String
    var x: Double, z: Double, floor: Double, yaw: Double
    var nx: Double, nz: Double
    var wall: String
}

/// Console units against the solid walls of the `computer` sectors: banks of up to MAX_PER_WALL units,
/// centred on each long wall, kept CONSOLE_END from the wall's ends and off any spot where a switch or a door
/// frame sits.
func planConsoles(_ level: Level, _ switches: [SwitchPlan] = []) -> [ConsolePlan] {
    var out: [ConsolePlan] = []
    for w in level.walls {
        if w.kind != "solid" { continue }
        guard let s = level.byId[w.front], s.tags.contains("computer") else { continue }
        let ax = w.a[0], az = w.a[1], bx = w.b[0], bz = w.b[1]
        let len = hypot(bx - ax, bz - az)
        let usable = len - 2 * CONSOLE_END
        let n = min(MAX_PER_WALL, Int(((usable + CONSOLE_GAP) / (CONSOLE_W + CONSOLE_GAP)).rounded(.down)))
        if n < 1 { continue }
        let ux = (bx - ax) / len, uz = (bz - az) / len
        let nx = uz, nz = -ux // into the front sector (wallQuads' rule)
        let span = Double(n) * CONSOLE_W + Double(n - 1) * CONSOLE_GAP
        for k in 0..<n {
            let t = (len - span) / 2 + Double(k) * (CONSOLE_W + CONSOLE_GAP) + CONSOLE_W / 2
            let x = ax + ux * t, z = az + uz * t
            // The whole footprint stands on this sector's floor, clear of other walls, switches and frames.
            var ok = true
            for du in [-CONSOLE_W / 2 + 0.02, 0, CONSOLE_W / 2 - 0.02] {
                let px = x + ux * du + nx * (CONSOLE_DEPTH / 2), pz = z + uz * du + nz * (CONSOLE_DEPTH / 2)
                if sectorAt(level, px, pz)?.id != s.id { ok = false }
            }
            if clearanceAt(level, x + nx * 0.6, z + nz * 0.6) < 0.55 { ok = false } // a corner or a jutting wall right in front
            if switches.contains(where: { hypot($0.x - x, $0.z - z) < CONSOLE_W / 2 + 0.3 }) { ok = false }
            if !ok { continue }
            out.append(ConsolePlan(id: "console-\(out.count)", sector: s.id, x: x, z: z, floor: s.floor, yaw: atan2(nx, nz), nx: nx, nz: nz, wall: "\(w.front):\(key(w.a))"))
            if out.count >= MAX_CONSOLES { return out }
        }
    }
    return out
}
