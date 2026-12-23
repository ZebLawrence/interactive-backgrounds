import Metal
import simd

// Hangar — Light rig: the level's fixtures as meshes and live lights, shadows, flicker and Emergency Power
// (lights.js).
//
// Every fixture has a mesh: strips a housing and a glowing diffuser, lamps a shade with a glowing bulb on a
// cable to the ceiling, emergency fixtures a red lens. Live lights are fixed pools that follow the camera
// (lightplan.updateSlots), so the shader's light count never changes and nothing pops:
//   - RECT_SLOTS rectangular area lights for the nearest live strips (no shadows: three's area lights cannot
//     cast them);
//   - LAMP_SLOTS spot lights for the nearest live lamps, the first 4 (2 in Low Power) casting 2048 px shadows;
//   - RED_SLOTS red spot lights for the nearest emergency points, at 0 unless Emergency Power is on.
// Far fixtures are their glowing mesh alone. Intensities are three r155+ physical units: spot lights in
// candela, area lights in nits (cd/m²). Colours are kept in the lights, surfaces stay neutral (guidelines
// section 1): strips a cold fluorescent white, lamps warm sodium amber, emergency a deep red.

let RECT_SLOTS = 6
let LAMP_SLOTS = 6
let RED_SLOTS = 4
let SHADOW_CASTERS = 4
let SHADOW_CASTERS_LOW = 2
private let SLOT_FADE = 0.8 // s for a pooled light to fade in or out as the camera moves
private let ROOM_FADE = 0.7 // s for a wall switch to take a room's lights down or up (eased, never a pop)

private let STRIP_COLOR = V3(0.82, 0.92, 1.0) // ~6500 K tube
private let LAMP_COLOR = V3(1.0, 0.66, 0.34) // high-pressure sodium
private let RED_COLOR = V3(1.0, 0.04, 0.02)
private let STRIP_NITS = 140.0 // area light luminance
private let STRIP_WIDTH = 0.14 // m, the diffuser
private let LAMP_CD = 150.0
let LAMP_RANGE = 14.0 // m
private let RED_CD = 140.0
private let RED_RANGE = 13.0
private let PULSE_HZ = 0.4
// Glow of the meshes themselves (linear multipliers on an unlit colour; above 1 is "brighter than white").
private let STRIP_GLOW = 6.0, LAMP_GLOW = 9.0, RED_GLOW = 1.6, RED_IDLE = 0.05
// Fill: a low ambient keeps the darks dark (albedo x ~0.05). Reflections come from the room probes
// (probes.js), re-baked when Emergency Power settles, so they dim with the lights by themselves.
private let AMBIENT_NORMAL = V3(0.55, 0.62, 0.75), AMBIENT_EMERGENCY = V3(0.5, 0.08, 0.06)
private let AMBIENT_I_NORMAL: Float = 0.16, AMBIENT_I_EMERGENCY: Float = 0.45
// The lamps' cones (three's SpotLight angle and penumbra) and shadow settings.
private let LAMP_ANGLE = 1.0, LAMP_PENUMBRA = 0.6
private let RED_ANGLE = 1.45, RED_PENUMBRA = 0.9
let LAMP_SHADOW_SIZE = 2048
// POM moves no depth, so the receiver is the flat polygon: a small bias and a normal offset keep acne off
// the relief-mapped floors and walls without detaching the shadow of a step edge.
private let LAMP_SHADOW_BIAS: Float = -0.0004
private let LAMP_SHADOW_NORMAL_BIAS: Float = 0.025
private let LAMP_SHADOW_NEAR: Float = 0.1

private func smooth(_ w: Double) -> Double { w * w * (3 - 2 * w) }

/// A live spot light as the shader takes it.
struct SpotState {
    var position = V3.zero
    var range: Float = 0
    /// From the target toward the light.
    var direction = V3(0, 1, 0)
    var coneCos: Float = 0
    var penumbraCos: Float = 0
    /// Colour x candela.
    var color = V3.zero
    /// Slice of the shadow array, or -1.
    var shadow = -1
    /// World to the shadow camera's clip space.
    var matrix = matrix_identity_float4x4
    /// What the map was drawn for: the fixture, so a slot that holds its lamp need not be redrawn for it.
    var fixture: Int?
}

struct RectState {
    var position = V3.zero
    var halfWidth = V3.zero
    var halfHeight = V3.zero
    /// Colour x nits.
    var color = V3.zero
}

final class LightRig {
    private final class Pooled {
        let slot = LightSlot()
        var placed: Int?
    }

    private struct Glow {
        let mat: Material
        let base: V3
        let glow: Double
        let red: Bool
    }

    let plan: [Fixture]
    let level: Level?
    private(set) var time = 0.0
    let points: [EmergencyPoint]
    /// The fixtures' meshes (the web version's `group`).
    private(set) var items: [Item] = []

    private let housing = Material(hex: 0x2a2c2e, roughness: 0.55, metalness: 0.6, name: "fixture-housing")
    private let shadeMat = Material(hex: 0x2a2c2e, roughness: 0.55, metalness: 0.6, side: .double, name: "fixture-shade")
    private let cableMat = Material(hex: 0x111111, roughness: 0.8, name: "fixture-cable")
    private var glows: [Glow] = []
    private var beaconGlows: [(mat: Material, base: V3)?] = []

    private let rectSlots = (0..<RECT_SLOTS).map { _ in Pooled() }
    private let lampSlots = (0..<LAMP_SLOTS).map { _ in Pooled() }
    private let redSlots = (0..<RED_SLOTS).map { _ in Pooled() }
    private var lowPower: Bool?
    private(set) var nShadow = SHADOW_CASTERS

    // What the renderer reads each frame.
    private(set) var rects = [RectState](repeating: RectState(), count: RECT_SLOTS)
    /// The lamps, then the red lamps.
    private(set) var spots = [SpotState](repeating: SpotState(), count: LAMP_SLOTS + RED_SLOTS)
    private(set) var ambient = V3.zero

    // Wall switches: per light room (lightplan.lightRooms index), a target and an eased level 0..1.
    private let roomOf: [String: Int]?
    private var roomTarget: [Int: Double] = [:]
    private var roomLevel: [Int: Double] = [:]

    /// `plan` is the output of planLights over annotateFixtures. `level` (for ceiling heights, so cables reach
    /// the ceiling) is optional.
    init(_ plan: [Fixture], level: Level? = nil, rooms: [String: Int]? = nil) {
        self.plan = plan
        self.level = level
        roomOf = rooms
        points = emergencyPoints(plan)
        glows = plan.map { buildFixture($0) }
        beaconGlows = points.map { $0.source == "beacon" ? buildBeacon($0) : nil }
        setLowPower(false)
    }

    private func room(_ sectorId: String) -> Int? {
        roomOf?[sectorId] ?? plan.first { $0.sector == sectorId }?.room
    }

    /// A wall switch: the lights of `sectorId`'s room fade off or back on. Emergency Power still overrides.
    @discardableResult func setRoom(_ sectorId: String, _ on: Bool) -> Bool {
        guard let room = room(sectorId) else { return false }
        roomTarget[room] = on ? 1 : 0
        if roomLevel[room] == nil { roomLevel[room] = 1 }
        return true
    }

    /// Is `sectorId`'s room switched on (its target, not the fade)?
    func roomOn(_ sectorId: String) -> Bool {
        guard let room = room(sectorId) else { return true }
        return (roomTarget[room] ?? 1) > 0.5
    }

    /// True while any room is still fading.
    var roomsMoving: Bool {
        for (room, t) in roomTarget where roomLevel[room] != t { return true }
        return false
    }

    /// Switch level of fixture i's room, eased.
    private func roomK(_ i: Int) -> Double {
        guard let lv = roomLevel[plan[i].room] else { return 1 }
        return smooth(lv)
    }

    private func ceilAt(_ sector: String?) -> Double? {
        guard let id = sector, let s = level?.byId[id], !s.has("sky") else { return nil }
        return s.ceil
    }

    private func glowMat(_ color: V3) -> Material { Material.basic(color, name: "fixture-glow") }

    @discardableResult private func add(_ data: MeshData, _ material: Material, _ model: simd_float4x4, sector: String?) -> Item {
        let it = Item(data, material, name: material.name)
        it.model = model
        it.sector = sector
        items.append(it)
        return it
    }

    /// A vertical cable (or hanger rod) from y0 up to the ceiling, if there is one above.
    private func cable(_ x: Double, _ y0: Double, _ z: Double, _ ceil: Double?, _ r: Double = 0.006, sector: String?) {
        guard let ceil, ceil - y0 >= 0.02 else { return }
        let h = ceil - y0
        add(Geometry.cylinder(top: Float(r), bottom: Float(r), height: Float(h), radialSegments: 6), cableMat,
            simd_float4x4(translation: V3(Float(x), Float(y0 + h / 2), Float(z))), sector: sector)
    }

    private func buildFixture(_ f: Fixture) -> Glow {
        let ceil = ceilAt(f.sector)
        let at = V3(Float(f.x), Float(f.y), Float(f.z))
        if f.kind == "strip" {
            let len = f.len ?? 1.2
            let d = f.dir ?? D3(1, 0, 0)
            let g = simd_float4x4(translation: at) * simd_float4x4(rotationY: Float(atan2(-d[2], d[0])))
            add(Geometry.box(Float(len + 0.08), 0.09, 0.2), housing, g * simd_float4x4(translation: V3(0, 0.05, 0)), sector: f.sector)
            let mat = glowMat(STRIP_COLOR)
            add(Geometry.box(Float(len), 0.02, Float(STRIP_WIDTH)), mat, g, sector: f.sector).noProbe = true
            // Hangers where the strip hangs below the ceiling.
            if let ceil, ceil - (f.y + 0.095) > 0.03 {
                for s in [-0.4, 0.4] {
                    let p = g.point(V3(Float(s * len), 0.095, 0))
                    cable(Double(p.x), Double(p.y), Double(p.z), ceil, 0.008, sector: f.sector)
                }
            }
            return Glow(mat: mat, base: STRIP_COLOR, glow: STRIP_GLOW, red: false)
        }
        if f.kind == "lamp" {
            add(openCylinder(top: 0.07, bottom: 0.22, height: 0.2, radialSegments: 24), shadeMat,
                simd_float4x4(translation: at + V3(0, 0.1, 0)), sector: f.sector)
            add(Geometry.cylinder(top: 0.075, bottom: 0.075, height: 0.04, radialSegments: 16), housing,
                simd_float4x4(translation: at + V3(0, 0.21, 0)), sector: f.sector)
            let mat = glowMat(LAMP_COLOR)
            // rotation.x = PI / 2: faces down
            add(circle(radius: 0.2, segments: 24), mat, simd_float4x4(translation: at + V3(0, 0.02, 0)) * simd_float4x4(rotationX: .pi / 2),
                sector: f.sector).noProbe = true
            cable(f.x, f.y + 0.23, f.z, ceil, sector: f.sector)
            return Glow(mat: mat, base: LAMP_COLOR, glow: LAMP_GLOW, red: false)
        }
        // Emergency fixture: a small housing with a red lens underneath.
        add(Geometry.box(0.26, 0.1, 0.14), housing, simd_float4x4(translation: at + V3(0, 0.06, 0)), sector: f.sector)
        let mat = glowMat(RED_COLOR)
        add(Geometry.box(0.2, 0.03, 0.1), mat, simd_float4x4(translation: at), sector: f.sector).noProbe = true
        cable(f.x, f.y + 0.11, f.z, ceil, 0.01, sector: f.sector)
        return Glow(mat: mat, base: RED_COLOR, glow: RED_GLOW, red: true)
    }

    private func buildBeacon(_ p: EmergencyPoint) -> (mat: Material, base: V3) {
        let mat = glowMat(RED_COLOR)
        let at = V3(Float(p.x), Float(p.y), Float(p.z))
        add(Geometry.box(0.12, 0.05, 0.07), mat, simd_float4x4(translation: at), sector: p.sector).noProbe = true
        add(Geometry.box(0.14, 0.03, 0.09), housing, simd_float4x4(translation: at + V3(0, 0.04, 0)), sector: p.sector)
        return (mat, RED_COLOR)
    }

    /// Low Power: 2 shadow casters instead of 4 (the other slots light without shadows).
    func setLowPower(_ on: Bool) {
        if lowPower == on { return }
        lowPower = on
        nShadow = on ? SHADOW_CASTERS_LOW : SHADOW_CASTERS
    }

    /// Brightness of fixture i right now, before Emergency Power: 0 dead, flicker for failing tubes.
    private func liveness(_ i: Int) -> Double {
        let f = plan[i]
        return f.dead ? 0 : flickerAt(f.flicker, time) * roomK(i)
    }

    /// dt in s, camPos, emergency 0..1 (already eased by the caller), lowPower, camDir an optional view
    /// direction (lamps in front are preferred as shadow casters).
    func update(_ dtIn: Double, _ camPos: D3, _ emergency: Double, _ lowPower: Bool, _ camDir: D3? = nil) {
        var dt = dtIn
        if !(dt.isFinite && dt >= 0) { dt = 0 } // a NaN dt would poison the clock, and every flicker after it
        time += dt
        setLowPower(lowPower)
        let e = min(1, max(0, emergency.isFinite ? emergency : 0))
        let main = 1 - e
        let pulse = 0.8 + 0.2 * sin(2 * Double.pi * PULSE_HZ * time)
        let step = dt > 0 ? dt / ROOM_FADE : 0
        for (room, t) in roomTarget {
            let lv = roomLevel[room] ?? 1
            roomLevel[room] = t > lv ? min(t, lv + step) : max(t, lv - step)
        }

        // Glowing meshes.
        for (i, g) in glows.enumerated() {
            let k = g.red ? RED_IDLE + (RED_GLOW * pulse - RED_IDLE) * e : g.glow * liveness(i) * main
            // A dead or switched-off tube is dull glass, not black.
            g.mat.color = g.base * Float(max(k, g.red ? 0 : 0.035))
        }
        for b in beaconGlows { if let b { b.mat.color = b.base * Float(RED_IDLE + (RED_GLOW * 0.6 * pulse - RED_IDLE) * e) } }

        // Strips: nearest live strips get the area lights.
        updateSlots(rectSlots.map { $0.slot }, pickNearest(plan, camPos, RECT_SLOTS, keep: { f, _ in f.kind == "strip" && !f.dead }), dt, SLOT_FADE)
        for (k, s) in rectSlots.enumerated() {
            guard let id = s.slot.id else { rects[k].color = .zero; continue }
            let f = plan[id]
            if s.placed != id {
                let d = f.dir ?? D3(1, 0, 0)
                var h = hypot(d[0], d[2])
                if h == 0 { h = 1 }
                // The light's basis: x along the tube, z up, so -z (emitting) points down.
                let xa = V3(Float(d[0] / h), 0, Float(d[2] / h)), za = V3(0, 1, 0)
                let ya = simd_cross(za, xa)
                rects[k].position = V3(Float(f.x), Float(f.y - 0.012), Float(f.z))
                rects[k].halfWidth = xa * Float((f.len ?? 1.2) / 2)
                rects[k].halfHeight = ya * Float(STRIP_WIDTH / 2)
                s.placed = id
            }
            rects[k].color = STRIP_COLOR * Float(STRIP_NITS * smooth(s.slot.w) * liveness(id) * main)
        }

        // Lamps: the first nShadow slots cast shadows and take the best-placed lamps; the rest take the next ones.
        let ranked = pickShadowCasters(plan, camPos, LAMP_SLOTS, camDir)
        updateSlots(lampSlots.prefix(nShadow).map { $0.slot }, Array(ranked.prefix(nShadow)), dt, SLOT_FADE)
        updateSlots(lampSlots.dropFirst(nShadow).map { $0.slot }, Array(ranked.dropFirst(nShadow)), dt, SLOT_FADE)
        for (k, s) in lampSlots.enumerated() {
            spots[k].shadow = k < nShadow ? k : -1
            guard let id = s.slot.id else { spots[k].color = .zero; spots[k].fixture = nil; continue }
            let f = plan[id]
            if s.placed != id {
                place(&spots[k], V3(Float(f.x), Float(f.y - 0.03), Float(f.z)), range: LAMP_RANGE, angle: LAMP_ANGLE, penumbra: LAMP_PENUMBRA)
                s.placed = id
            }
            spots[k].fixture = id
            spots[k].color = LAMP_COLOR * Float(LAMP_CD * smooth(s.slot.w) * liveness(id) * main)
        }

        // Emergency: the nearest red points, only while Emergency Power is on (the pool still tracks the camera
        // when off, so turning it on fades in the right lights).
        updateSlots(redSlots.map { $0.slot }, pickNearest(points, camPos, RED_SLOTS), dt, SLOT_FADE)
        for (k, s) in redSlots.enumerated() {
            let j = LAMP_SLOTS + k
            guard let id = s.slot.id else { spots[j].color = .zero; continue }
            let p = points[id]
            if s.placed != id {
                place(&spots[j], V3(Float(p.x), Float(p.y - 0.05), Float(p.z)), range: RED_RANGE, angle: RED_ANGLE, penumbra: RED_PENUMBRA)
                s.placed = id
            }
            spots[j].color = RED_COLOR * Float(RED_CD * smooth(s.slot.w) * e * pulse * (p.source == "beacon" ? 0.8 : 1))
        }

        ambient = simd_mix(AMBIENT_NORMAL, AMBIENT_EMERGENCY, V3(repeating: Float(e))) * (AMBIENT_I_NORMAL + (AMBIENT_I_EMERGENCY - AMBIENT_I_NORMAL) * Float(e))
    }

    /// A spot light hung at `p`, aimed straight down (its target 5 m below), with three's SpotLightShadow
    /// camera: a perspective view 2 x angle wide from 0.1 m to the light's range.
    private func place(_ s: inout SpotState, _ p: V3, range: Double, angle: Double, penumbra: Double) {
        s.position = p
        s.range = Float(range)
        s.direction = V3(0, 1, 0)
        s.coneCos = Float(cos(angle))
        s.penumbraCos = Float(cos(angle * (1 - penumbra)))
        // Looking down -y: three's lookAt nudges the degenerate up vector, which leaves x = +x, y = -z.
        let view = simd_float4x4(basisX: V3(1, 0, 0), y: V3(0, 0, -1), z: V3(0, 1, 0), position: p).inverse
        let proj = simd_float4x4(perspectiveFovY: Float(2 * angle), aspect: 1, near: LAMP_SHADOW_NEAR, far: Float(range))
        s.matrix = proj * view
    }

    static var shadowBias: Float { LAMP_SHADOW_BIAS }
    static var shadowNormalBias: Float { LAMP_SHADOW_NORMAL_BIAS }
}

/// `new THREE.CylinderGeometry(rt, rb, h, n, 1, true)`: the side wall only.
func openCylinder(top rt: Float, bottom rb: Float, height h: Float, radialSegments n: Int) -> MeshData {
    var m = Geometry.cylinder(top: rt, bottom: rb, height: h, radialSegments: n)
    let sideVerts = 2 * (n + 1)
    m.positions = Array(m.positions.prefix(sideVerts))
    m.normals = Array(m.normals.prefix(sideVerts))
    m.uvs = Array(m.uvs.prefix(sideVerts))
    m.indices = Array(m.indices.prefix(n * 6))
    return m
}

/// `new THREE.CircleGeometry(radius, segments)`: a disc in the xy plane facing +z.
func circle(radius r: Float, segments n: Int) -> MeshData {
    var m = MeshData()
    m.positions.append(.zero); m.normals.append(V3(0, 0, 1)); m.uvs.append(V2(0.5, 0.5))
    for s in 0...n {
        let a = Float(s) / Float(n) * TAU
        m.positions.append(V3(r * cos(a), r * sin(a), 0))
        m.normals.append(V3(0, 0, 1))
        m.uvs.append(V2((cos(a) + 1) / 2, (sin(a) + 1) / 2))
    }
    for i in 1...n { m.indices += [UInt32(i), UInt32(i + 1), 0] }
    return m
}
