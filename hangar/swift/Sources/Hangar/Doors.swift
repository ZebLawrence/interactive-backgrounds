import Foundation
import simd

// Hangar — Doors, the lift and the wall switches: the base reacting to the walker and to clicks (doors.js).
//
// Doors (Ruling R15): every door sector gets a real frame on both portal faces, brushed-steel jambs and
// lintel with depth, an architrave where the room's wall carries on beside the opening, and a hazard-striped
// threshold plate; and two panels split along a horizontal seam (hazard bands either side of it) that part
// in OPEN_TIME with an ease, the top one into the lintel space above the door's ceiling, the bottom one into
// the floor. A door opens while the walker announces it (Walker calls onApproach for doors on its path within
// 3 m, and while it stands in one) and closes NEAR_HOLD after the last announcement, never while the walker
// is in or right beside it. A click opens a closed door for CLICK_HOLD, or closes an open one the walker is
// not using. Door sectors keep their ceiling at the open height (Ruling R1): the passage itself never moves.
//
// The lift: the lift sector's floor rides on a steel block (skirt down to below the low landing), eased at
// up to LIFT_V; Walker drives it through ride/call completions and reads height() and duration().
// Switches: a plate with a toggle lever and a status lamp on the wall beside a door; each one switches its
// room's lights (LightRig.setRoom).
//
// Where three.js nests meshes in groups, each item here keeps its matrix inside its group and the group's
// matrix is multiplied in when the group moves (a panel sliding, the lift riding, a lever tipping).

let OPEN_TIME = 1.2 // s for the panels to part or meet
let NEAR_HOLD = 4.0 // s a door stays open after the walker's last announcement
let CLICK_HOLD = 10.0 // s a clicked door stays open
private let KEEP_CLEAR = 0.8 // m: never close while the walker is this close to the door sector
private let PANEL_T = 0.08 // panel thickness
private let SEAM = 0.004 // gap between the closed panels
private let BAND = 0.1 // hazard band height either side of the seam
private let LIFT_V = 0.6 // m/s, the lift's peak speed (smoothstep: average is 2/3 of it)

private func smooth(_ t: Double) -> Double { t * t * (3 - 2 * t) }
private func clamp01(_ v: Double) -> Double { v < 0 ? 0 : v > 1 ? 1 : v }
private func rotY(_ a: Double) -> simd_quatf { quatAxis(Float(a), 0, 1, 0) }
private func rotX(_ a: Double) -> simd_quatf { quatAxis(Float(a), 1, 0, 0) }
private func v3(_ x: Double, _ y: Double, _ z: Double) -> V3 { V3(Float(x), Float(y), Float(z)) }

// Greybox stand-ins worn until the scanned material arrives.
private let PROP_GREYS: [String: (color: Int, metalness: Float, roughness: Float)] = [
    "mat:steel-brushed": (0xa9b0b6, 0.9, 0.35),
    "mat:steel": (0x8d96a0, 0.8, 0.5),
    "mat:hazard": (0xd9a81e, 0.3, 0.6),
    "mat:diamond-plate": (0x9aa0a6, 0.9, 0.4),
    "mat:computer": (0x4d6a7c, 0.7, 0.5),
    "mat:rust": (0x6b4630, 0.4, 0.8),
    "mat:rubber": (0x1b1b1b, 0, 0.75),
]

/// Materials for the props by manifest tag: greybox until set() hands over the scanned material, then every
/// item that wears the tag switches.
final class PropMaterials {
    private var current: [String: Material] = [:]
    private var items: [String: [Item]] = [:]

    /// The material for `tag` now; `item` (optional) is switched when the scanned one arrives.
    @discardableResult func get(_ tag: String, _ item: Item? = nil) -> Material {
        let m: Material
        if let c = current[tag] {
            m = c
        } else {
            let g = PROP_GREYS[tag] ?? (color: 0x888888, metalness: 0.5, roughness: 0.6)
            m = Material(hex: g.color, roughness: g.roughness, metalness: g.metalness, name: "\(tag) (grey)")
            current[tag] = m
        }
        if let item, !(items[tag]?.contains { $0 === item } ?? false) { items[tag, default: []].append(item) }
        return m
    }

    func has(_ tag: String) -> Bool { items[tag] != nil }

    func set(_ tag: String, _ material: Material?) {
        guard let material else { return }
        current[tag] = material
        for it in items[tag] ?? [] { it.material = material }
    }
}

/// A box sx x sy x sz centred on the origin whose UVs are in metres / 2 (the level's convention, Ruling R3), so
/// scanned materials keep their texel density on every face whatever the box's size.
func boxGeo(_ sx: Double, _ sy: Double, _ sz: Double) -> MeshData {
    var g = Geometry.box(Float(sx), Float(sy), Float(sz))
    // BoxGeometry faces in order +x, -x, +y, -y, +z, -z, four vertices each: (u, v) spans (z, y), (x, z), (x, y).
    let span: [(Double, Double)] = [(sz, sy), (sz, sy), (sx, sz), (sx, sz), (sx, sy), (sx, sy)]
    for f in 0..<6 {
        for k in 0..<4 {
            let i = f * 4 + k
            g.uvs[i] = V2(g.uvs[i].x * Float(span[f].0) / 2, g.uvs[i].y * Float(span[f].1) / 2)
        }
    }
    return g
}

/// An item of `geo` wearing the props' material for `tag` (switched when the scan arrives).
private func tagged(_ geo: MeshData, _ tag: String, _ assets: PropMaterials, keep: Bool) -> Item {
    let it = Item(geo, assets.get(tag), keep: keep)
    it.material = assets.get(tag, it)
    return it
}

/// An item placed in a door's frame: (along, y, across) in the door's axes, `sector` for its probe.
private func placed(_ it: Item, _ f: DoorFrame, _ along: Double, _ y: Double, _ across: Double, _ sector: String) -> Item {
    let p = doorPoint(f, along, across)
    // Local x runs along the opening (u), local z through it (n).
    it.model = compose(v3(p[0], y, p[1]), rotY(atan2(-f.u[1], f.u[0])))
    it.castShadow = true
    it.receiveShadow = true
    it.sector = sector
    return it
}

final class Doors {
    /// One door's panel half: its parts (each with its matrix inside the panel) and how far it slides.
    final class Panel {
        var parts: [(item: Item, local: simd_float4x4)] = []
        var x = 0.0, z = 0.0, yaw = 0.0
        var closedY = 0.0, travel = 0.0

        func place(_ y: Double) {
            let m = compose(v3(x, y, z), rotY(yaw))
            for p in parts { p.item.model = m * p.local }
        }
    }

    final class Door {
        let f: DoorFrame
        var t = 0.0, last = -Double.infinity, hold = 0.0
        var panels: [Panel] = []
        let sun: Bool
        var moving = false
        init(_ f: DoorFrame, sun: Bool) { self.f = f; self.sun = sun }
    }

    let level: Level
    let assets: PropMaterials
    /// The three.js group: every frame and panel mesh.
    private(set) var items: [Item] = []
    let frames: [DoorFrame]
    private(set) var time = 0.0
    private(set) weak var walker: Walker?
    private(set) var interactive: [Item] = []
    private var byId: [String: Door] = [:]
    private var order: [Door] = []

    /// `meshes` is buildLevelMesh's output (unused for now: the passage lining stays as built), `assets` a
    /// PropMaterials. `sunlit` (the sectors the sun reaches) marks doors whose motion must refresh the sun's
    /// shadow map.
    init(_ level: Level, _ meshes: LevelMesh?, _ assets: PropMaterials, sunlit: Set<String> = []) {
        _ = meshes
        self.level = level
        self.assets = assets
        frames = doorFrames(level)
        for f in frames {
            let d = Door(f, sun: f.sides.contains { $0.room != nil && sunlit.contains($0.room!) } || sunlit.contains(f.sector))
            build(d)
            byId[f.sector] = d
            order.append(d)
        }
    }

    private func build(_ d: Door) {
        let f = d.f
        let A = assets
        let H = f.height, W = f.width
        func brushed(_ geo: MeshData) -> Item { tagged(geo, "mat:steel-brushed", A, keep: true) }
        func hazard(_ geo: MeshData, keep: Bool) -> Item { tagged(geo, "mat:hazard", A, keep: keep) }
        func tag(_ m: Item) -> Item { m.interactive = (kind: "door", id: f.sector); interactive.append(m); return m }
        for side in f.sides {
            let face = (f.depth / 2) * side.s
            let sec = side.room ?? f.sector
            // Jambs and lintel, centred on the portal plane: half in the passage, half standing proud of the room's wall.
            for sg in [-1.0, 1.0] { items.append(tag(placed(brushed(boxGeo(JAMB, H, FRAME_DEPTH)), f, sg * (W / 2 - JAMB / 2), f.floor + H / 2, face, sec))) }
            items.append(tag(placed(brushed(boxGeo(W - 2 * JAMB, LINTEL, FRAME_DEPTH)), f, 0, f.ceil - LINTEL / 2, face, sec)))
            // Architrave: a flat plate on the room's wall round the opening, where the wall carries on beside it.
            if let room = side.room.flatMap({ level.byId[$0] }) {
                for sg in [-1.0, 1.0] {
                    if !wallBeside(level, f, side, sg * (W / 2 + 0.06)) { continue }
                    let top = min(room.ceil, f.ceil + 0.1)
                    items.append(tag(placed(brushed(boxGeo(0.1, top - room.floor, 0.024)), f, sg * (W / 2 + 0.05), room.floor + (top - room.floor) / 2, face + side.s * 0.012, sec)))
                }
                if room.ceil > f.ceil + 0.12 { items.append(tag(placed(brushed(boxGeo(W + 0.2, 0.1, 0.024)), f, 0, f.ceil + 0.05, face + side.s * 0.012, sec))) }
            }
            // Hazard threshold plate under the frame, on the passage's own floor (never over a lower room or the lift).
            let plate = placed(hazard(boxGeo(W - 2 * JAMB, 0.012, FRAME_DEPTH / 2), keep: false), f, 0, f.floor + 0.006, face - side.s * (FRAME_DEPTH / 4), f.sector)
            plate.castShadow = false
            items.append(plate)
        }
        // Panels: bottom and top halves meeting at a horizontal seam, with hazard bands either side of it.
        let half = (H - SEAM) / 2
        for which in [-1.0, 1.0] { // -1 bottom, +1 top
            let p = Panel()
            func part(_ geo: MeshData, _ mtag: String, _ local: simd_float4x4 = matrix_identity_float4x4) -> Item {
                let m = tagged(geo, mtag, A, keep: true)
                m.castShadow = true
                m.receiveShadow = true
                m.sector = f.sector
                p.parts.append((tag(m), local))
                items.append(m)
                return m
            }
            _ = part(boxGeo(W - 0.02, half, PANEL_T), "mat:steel")
            for fs in [-1.0, 1.0] {
                let band = part(boxGeo(W - 0.02, BAND, 0.006), "mat:hazard",
                                simd_float4x4(translation: v3(0, -which * (half / 2 - BAND / 2), fs * (PANEL_T / 2 + 0.003))))
                band.castShadow = false
            }
            p.x = f.c[0]; p.z = f.c[1]
            p.yaw = atan2(-f.u[1], f.u[0])
            p.closedY = f.floor + (which < 0 ? half / 2 : H - half / 2)
            p.travel = which * (half + 0.03)
            p.place(p.closedY)
            d.panels.append(p)
        }
    }

    /// The walker, so a door never closes on it (set by the scene).
    func setWalker(_ w: Walker?) { walker = w }

    /// The doors as the walker's options take them.
    var walkerDoors: WalkerDoors {
        WalkerDoors(isOpen: { [unowned self] id in self.isOpen(id) }, onApproach: { [unowned self] id in self.onApproach(id) })
    }

    /// Fully open: the walker may step in.
    func isOpen(_ sectorId: String) -> Bool {
        guard let d = byId[sectorId] else { return true }
        return d.t >= 1
    }

    /// The walker's path reaches this door within 3 m (or it stands in it): open, and stay open a while.
    func onApproach(_ sectorId: String) {
        if let d = byId[sectorId] { d.last = time }
    }

    /// A click: open a closed door for a while, or close an open one the walker is not near.
    @discardableResult func operate(_ sectorId: String) -> Bool {
        guard let d = byId[sectorId] else { return false }
        if wanted(d, nil) {
            if near(d) || time - d.last < 0.5 { return false } // the walker is using it
            d.last = -Double.infinity
            d.hold = 0
        } else {
            d.hold = CLICK_HOLD
        }
        return true
    }

    private func near(_ d: Door, _ pose: Pose? = nil) -> Bool {
        let px: Double, pz: Double, feet: Double
        let f = d.f
        // Same storey only: on the lift's lower landing the walker stands right under the exit door's sill.
        if let p = pose {
            px = p.x; pz = p.z
            feet = p.y.isFinite ? p.y - 1.7 : f.floor // a pose (eye height)
        } else if let w = walker {
            px = w.x; pz = w.z
            feet = w.floor.isFinite ? w.floor : f.floor // a Walker
        } else {
            return false
        }
        if !px.isFinite || !pz.isFinite { return false }
        if feet < f.floor - 0.8 || feet > f.ceil { return false }
        let rx = px - f.c[0], rz = pz - f.c[1]
        let a = abs(rx * f.u[0] + rz * f.u[1]) - f.width / 2, n = abs(rx * f.n[0] + rz * f.n[1]) - f.depth / 2
        return hypot(max(a, 0), max(n, 0)) < KEEP_CLEAR
    }

    private func wanted(_ d: Door, _ pose: Pose?) -> Bool {
        time - d.last < NEAR_HOLD || d.hold > 0 || near(d, pose)
    }

    /// Steps every door; returns true if a door the sun can see moved (the scene refreshes the sun's shadow).
    @discardableResult func update(_ dt: Double, _ walkerPose: Pose?) -> Bool {
        let dt = dt.isFinite ? min(max(dt, 0), 0.25) : 0
        time += dt
        var sun = false
        for d in order {
            d.hold = max(0, d.hold - dt)
            let want = wanted(d, walkerPose)
            let t0 = d.t
            d.t = clamp01(d.t + (want ? dt : -dt) / OPEN_TIME)
            let moving = d.t != t0
            if moving || d.moving {
                let e = smooth(d.t)
                for p in d.panels { p.place(p.closedY + p.travel * e) }
                if d.sun { sun = true } // while moving, and once more on the frame it stops
            }
            d.moving = moving
        }
        return sun
    }

    /// Door state for checks: [sector: t] (0 shut, 1 open).
    var state: [String: Double] { byId.mapValues { $0.t } }
}

final class Lift {
    private struct Motion {
        var from: Double, to: Double, t: Double, dur: Double
        var resolve: () -> Void
    }

    let level: Level
    let def: LiftDef
    let sector: String
    private(set) var h: Double
    private var motion: Motion?
    /// The three.js group: the skirt under the platform.
    private(set) var items: [Item] = []
    private var skirt: [(item: Item, x: Double, z: Double, yaw: Double, liftY: Double)] = []
    /// The sector's floor meshes from buildLevelMesh: the platform's top.
    let tops: [Item]
    let sun: Bool
    let interactive: [Item] = []

    /// `def` is a Level lift (sector, low, high). The sector's floor mesh from buildLevelMesh becomes the
    /// platform's top; a skirt of brushed steel hangs from it to below the low landing, with a hazard band at
    /// the top edge.
    init(_ level: Level, _ meshes: LevelMesh, _ assets: PropMaterials, _ def: LiftDef, sunlit: Set<String> = []) {
        self.level = level
        self.def = def
        sector = def.sector
        h = def.low
        tops = (meshes.bySector[def.sector] ?? []).filter { $0.surface == "floor" }
        sun = sunlit.contains(def.sector)
        if let s = level.byId[def.sector] { buildSkirt(s, assets) }
        apply()
    }

    private func buildSkirt(_ s: Sector, _ A: PropMaterials) {
        let drop = def.high - def.low + 0.1
        let poly = s.poly
        for i in 0..<poly.count {
            let a = poly[i], b = poly[(i + 1) % poly.count]
            let ax = a[0], az = a[1], bx = b[0], bz = b[1]
            let len = hypot(bx - ax, bz - az)
            if len < 1e-3 { continue }
            let ox = -(bz - az) / len, oz = (bx - ax) / len // outward (the interior lies to the left of a->b)
            let mx = (ax + bx) / 2 - ox * 0.012, mz = (az + bz) / 2 - oz * 0.012
            let yaw = atan2(ox, oz)
            let rows: [(String, Double, Double)] = [("mat:steel-brushed", drop - 0.08, -0.08 - (drop - 0.08) / 2), ("mat:hazard", 0.08, -0.04)]
            for (tag, hh, y0) in rows {
                let m = tagged(boxGeo(len - 0.024, hh, 0.02), tag, A, keep: false)
                m.castShadow = true
                m.receiveShadow = true
                m.sector = s.id
                skirt.append((m, mx, mz, yaw, y0))
                items.append(m)
            }
        }
    }

    private func apply() {
        let dy = h - def.low
        for m in tops { m.model = simd_float4x4(translation: v3(0, dy, 0)) }
        for k in skirt { k.item.model = compose(v3(k.x, h + k.liftY, k.z), rotY(k.yaw)) }
    }

    func height(_ sectorId: String? = nil) -> Double { sectorId == nil || sectorId == sector ? h : .nan }

    /// Seconds a move from `from` to `to` takes (eased: the peak speed is LIFT_V).
    func duration(_ from: Double, _ to: Double) -> Double {
        let a = from.isFinite ? from : h, b = to.isFinite ? to : h
        return (abs(b - a) / LIFT_V) * 1.5
    }

    /// Start a move; `done` is called when the platform has arrived (the JavaScript's promise), or at once
    /// when another move replaces this one.
    func move(_ to: Double, _ done: @escaping () -> Void = {}) {
        if !to.isFinite { done(); return }
        let replaced = motion?.resolve
        let m = Motion(from: h, to: to, t: 0, dur: duration(h, to), resolve: done)
        if m.dur <= 1e-6 {
            h = to
            apply()
            motion = nil
            replaced?()
            done()
            return
        }
        motion = m
        replaced?()
    }

    /// At rest at height `h` (no move under way).
    func settled(_ height: Double) -> Bool { motion == nil && abs(h - height) < 1e-6 }

    /// Bring the platform to where the walker waits.
    func call(_ from: Double, _ to: Double, _ done: @escaping () -> Void = {}) { _ = from; move(to, done) }

    /// Carry the walker from `from` to `to`.
    func ride(_ from: Double, _ to: Double, _ done: @escaping () -> Void = {}) { _ = from; move(to, done) }

    /// The lift as the walker's options take it.
    var walkerLift: WalkerLift {
        WalkerLift(ride: { [unowned self] a, b, done in self.ride(a, b, done) },
                   call: { [unowned self] a, b, done in self.call(a, b, done) },
                   height: { [unowned self] id in self.height(id) },
                   duration: { [unowned self] a, b in self.duration(a, b) },
                   settled: { [unowned self] y in self.settled(y) })
    }

    /// Steps the platform; true if it moved and the sun can see it.
    @discardableResult func update(_ dt: Double) -> Bool {
        guard var m = motion else { return false }
        let dt = dt.isFinite ? min(max(dt, 0), 0.25) : 0
        m.t += dt
        let k = clamp01(m.t / m.dur)
        h = m.from + (m.to - m.from) * smooth(k)
        apply()
        if k >= 1 {
            motion = nil
            m.resolve()
        } else {
            motion = m
        }
        return sun
    }
}

final class Switches {
    final class Switch {
        let s: SwitchPlan
        let group: simd_float4x4
        let stick: Item
        let led: Material
        var k = 1.0
        init(_ s: SwitchPlan, _ group: simd_float4x4, _ stick: Item, _ led: Material) { self.s = s; self.group = group; self.stick = stick; self.led = led }

        /// The lever (a group at (0, -0.012, 0.03) turned about x) carries the stick, 0.02 up its own axis.
        func tip(_ angle: Double) {
            stick.model = group * compose(V3(0, -0.012, 0.03), rotX(angle)) * simd_float4x4(translation: V3(0, 0.02, 0))
        }
    }

    private weak var rig: LightRig?
    /// The three.js group: plates, housings, levers, lamps and the (invisible) click targets.
    private(set) var items: [Item] = []
    let list: [SwitchPlan]
    private(set) var interactive: [Item] = []
    private var byId: [String: Switch] = [:]
    private var order: [Switch] = []

    /// Wall switches (propplan.planSwitches); `rig` is the LightRig they drive.
    init(_ level: Level, _ frames: [DoorFrame], _ assets: PropMaterials, _ rig: LightRig?, _ hasLights: (String) -> Bool = { _ in true }) {
        self.rig = rig
        list = planSwitches(level, frames, hasLights)
        for s in list {
            // local +z points out of the wall
            let g = compose(v3(s.x + s.nx * 0.002, s.y, s.z + s.nz * 0.002), rotY(atan2(s.nx, s.nz)))
            let plate = tagged(boxGeo(0.1, 0.16, 0.014), "mat:steel-brushed", assets, keep: false)
            plate.model = g * simd_float4x4(translation: V3(0, 0, 0.007))
            let housing = Item(boxGeo(0.034, 0.05, 0.016), Material(hex: 0x1c1d1f, roughness: 0.5, metalness: 0.4))
            housing.model = g * simd_float4x4(translation: V3(0, -0.012, 0.022))
            let stick = Item(Geometry.cylinder(top: 0.0045, bottom: 0.0055, height: 0.04, radialSegments: 10), Material(hex: 0xc8ccd0, roughness: 0.3, metalness: 1))
            let led = Material.basic(linearColor(0x2aff60))
            let lamp = Item(Geometry.cylinder(top: 0.006, bottom: 0.006, height: 0.006, radialSegments: 12), led)
            lamp.model = g * compose(V3(0, 0.048, 0.016), rotX(Double.pi / 2))
            // Click target: an invisible box a little larger than the plate.
            let hit = Item(Geometry.box(0.22, 0.3, 0.08), Material.basic(V3(1, 1, 1)), keep: true)
            hit.visible = false
            hit.model = g * simd_float4x4(translation: V3(0, 0, 0.04))
            hit.interactive = (kind: "switch", id: s.id)
            for m in [plate, housing, stick, lamp] { m.castShadow = true; m.receiveShadow = true; m.sector = s.room }
            items += [plate, housing, stick, lamp, hit]
            interactive.append(hit)
            let w = Switch(s, g, stick, led)
            w.tip(Double.pi / 2 - 0.5)
            byId[s.id] = w
            order.append(w)
        }
    }

    @discardableResult func operate(_ id: String) -> Bool {
        guard let w = byId[id], let rig else { return false }
        return rig.setRoom(w.s.room, !rig.roomOn(w.s.room))
    }

    func update(_ dt: Double) {
        let dt = dt.isFinite ? min(max(dt, 0), 0.25) : 0
        for w in order {
            let on = rig?.roomOn(w.s.room) ?? true
            w.k = on ? min(1, w.k + dt / 0.15) : max(0, w.k - dt / 0.15)
            w.tip(Double.pi / 2 - 0.5 + (1 - smooth(w.k))) // sticks out of the wall: tipped up = on, down = off
            w.led.color = V3(on ? 0.16 : 1.6, on ? 1.6 : 0.06, on ? 0.38 : 0.03)
        }
    }
}
