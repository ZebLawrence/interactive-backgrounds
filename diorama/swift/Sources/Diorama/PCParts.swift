import Foundation
import simd

// Diorama — the parts of the computer, as geometry (pcparts.js).
//
// Everything is built in "design space": metres, at the real size of a desktop computer, with x to the right
// from the case's rear wall, y up from the floor of the main chamber (the top of the power-supply shroud) and
// z out of the motherboard tray toward the glass side panel. The skin (PC.swift) scales and places the result.
//
// Static geometry is collected in a Batch and merged into one mesh per material, because the scene is drawn
// many times a frame (the light probes, the reflection cube), and what costs there is the number of draw
// calls. Merged meshes get their texture coordinates from world position (a box projection per triangle,
// in units of the material's tile), so a scanned material has the same scale on every part and no part needs
// unwrapping.
//
// The layout is a real one: a full-size ATX board seen through the left side panel, so the rear of the case is
// on the left. Sizes are the real parts' (120 mm fans, a 133 mm DIMM, a 2.75-slot 300 mm graphics card, a
// 158 mm tower cooler).
//
// (`at`, `box`, `rbox`, `post`, `worldUV` and `Batch` are in MeshMore.swift.)

private let HALF_PI = Float.pi / 2

/// Position and normal only, unindexed: the common form everything is merged in.
private func plain(_ geo: MeshData) -> MeshData {
    var g = geo.positions.count == geo.indices.count && isSoup(geo) ? geo : geo.nonIndexed()
    g.uvs = []
    return g
}

private func isSoup(_ g: MeshData) -> Bool {
    for (i, v) in g.indices.enumerated() where Int(v) != i { return false }
    return true
}

/// Several geometries as one triangle soup (three's `mergeGeometries` of plain geometries).
func pcMerge(_ list: [MeshData]) -> MeshData { MeshData.merged(list.map(plain)) }

// ---------------------------------------------------------------------------------------------------------
// Fans
// ---------------------------------------------------------------------------------------------------------

/// A fan's rotor (hub and blades) about the z axis, facing +z. Blades are swept forward and twisted: steep at
/// the hub, flat at the tip, as a real axial fan's are, because the tip moves faster.
func pcRotorGeometry(_ size: Float, _ blades: Int = 9, _ depth: Float = 0.016) -> MeshData {
    let rh = size * 0.17, rt = size * 0.462, NR = 10, NC = 8
    var parts: [MeshData] = []
    let hub = Geometry.cylinder(top: rh, bottom: rh, height: depth, radialSegments: 40).rotatedX(HALF_PI)
    parts.append(plain(hub))
    let cap = Geometry.sphere(radius: rh, widthSegments: 40, heightSegments: 8, phiStart: 0, phiLength: TAU, thetaStart: 0, thetaLength: HALF_PI)
        .rotatedX(HALF_PI).scaled(1, 1, 0.18).translated(V3(0, 0, depth / 2))
    parts.append(plain(cap))
    for b in 0..<blades {
        var g = MeshData()
        let base = Float(b) * TAU / Float(blades), span = TAU / Float(blades) * 0.86
        for i in 0...NR {
            let f = Float(i) / Float(NR), r = rh * 0.96 + (rt - rh * 0.96) * f
            let sweep = 0.55 * f * f + 0.1 * f                   // the leading edge runs ahead toward the tip
            let chord = span * (0.78 + 0.22 * sin(f * .pi))      // widest at mid span
            let rise = depth * (0.92 - 0.5 * f)                  // how far the chord climbs along the axis: the twist
            for j in 0...NC {
                let c = Float(j) / Float(NC) - 0.5
                let th = base + sweep + c * chord
                let z = c * rise + (0.25 - c * c) * depth * 0.22 // a little camber
                g.positions.append(V3(cos(th) * r, sin(th) * r, z))
            }
        }
        for i in 0..<NR {
            for j in 0..<NC {
                let a = UInt32(i * (NC + 1) + j), c = a + UInt32(NC + 1)
                g.indices += [a, c, a + 1, a + 1, c, c + 1]
            }
        }
        g.computeVertexNormals()
        parts.append(plain(g))
    }
    return MeshData.merged(parts).worldUV(0.05)
}

/// The fixed parts of a case fan, facing +z: the frame (a square with the duct through it), four struts and
/// the motor's stator behind the hub, and the light ring round the duct.
func pcFanFrame(_ size: Float, _ thick: Float = 0.025) -> (frame: MeshData, struts: MeshData, ring: MeshData) {
    let h = size / 2, corner = size * 0.06, duct = size * 0.478
    let shape = Shape2()
    shape.moveTo(-h + corner, -h); shape.lineTo(h - corner, -h); shape.quadraticCurveTo(h, -h, h, -h + corner)
    shape.lineTo(h, h - corner); shape.quadraticCurveTo(h, h, h - corner, h)
    shape.lineTo(-h + corner, h); shape.quadraticCurveTo(-h, h, -h, h - corner)
    shape.lineTo(-h, -h + corner); shape.quadraticCurveTo(-h, -h, -h + corner, -h)
    shape.holes.append(Path2().absarc(0, 0, duct, 0, TAU, true))
    for (sx, sy) in [(Float(1), Float(1)), (1, -1), (-1, 1), (-1, -1)] { // the four screw holes
        shape.holes.append(Path2().absarc(sx * size * 0.4375, sy * size * 0.4375, size * 0.018, 0, TAU, true))
    }
    let frame = Geometry.extrude([shape], depth: thick - 0.001, curveSegments: 48, bevelThickness: 0.0005, bevelSize: 0.0005, bevelSegments: 2)
        .translated(V3(0, 0, -thick / 2 + 0.0005))
    var struts: [MeshData] = []
    for i in 0..<4 {
        let a = Float(i) * HALF_PI + 0.5
        struts.append(at(rbox(duct * 0.86, size * 0.035, 0.003, 0.0006), cos(a) * duct * 0.57, sin(a) * duct * 0.57, -thick / 2 + 0.0025, 0, 0, a))
    }
    struts.append(post(size * 0.165, 0.006, 32).translated(V3(0, 0, -thick / 2 + 0.004)))
    // The ring sits just inside the duct's mouth, clear of the frame (two surfaces sharing a place flicker).
    let ring = Geometry.torus(radius: duct - size * 0.017, tube: size * 0.015, radialSegments: 12, tubularSegments: 96)
        .scaled(1, 1, 0.7).translated(V3(0, 0, thick / 2 - size * 0.006))
    return (frame, pcMerge(struts), ring)
}

// ---------------------------------------------------------------------------------------------------------
// Cables
// ---------------------------------------------------------------------------------------------------------

/// A bundle of individually sleeved wires, `cols` x `rows` of them, following a path. `side` is the direction
/// the columns are spread along (it is kept square to the path all the way, so the ribbon does not twist).
func pcWireBundle(_ points: [V3], _ cols: Int, _ rows: Int, _ pitch: Float, _ radius: Float, _ side: V3) -> MeshData {
    let curve = Curve3(points, kind: .centripetal)
    let N = 28, ref = simd_normalize(side)
    var samples: [(p: V3, n: V3, b: V3)] = []
    for i in 0...N {
        let u = Float(i) / Float(N)
        let p = curve.pointAt(u), t = curve.tangentAt(u)
        var n = ref - t * ref.dot(t)
        if n.lengthSquared < 1e-6 { n = V3(0, 0, 1) - t * t.z }
        n = simd_normalize(n)
        let b = simd_normalize(t.cross(n))
        samples.append((p, n, b))
    }
    var wires: [MeshData] = []
    for c in 0..<cols {
        for r in 0..<rows {
            let u = (Float(c) - Float(cols - 1) / 2) * pitch, v = (Float(r) - Float(rows - 1) / 2) * pitch
            let path = Curve3(samples.map { $0.p + $0.n * u + $0.b * v })
            wires.append(plain(Geometry.tube(path, tubularSegments: 44, radius: radius, radialSegments: 7)))
        }
    }
    return MeshData.merged(wires)
}

// ---------------------------------------------------------------------------------------------------------
// The computer
// ---------------------------------------------------------------------------------------------------------

/// The chamber, in design metres.
struct PCLayout { let w: Float, h: Float, d: Float }

struct PCFan {
    var size: Float
    var pos: V3
    var rot: V3
    var ring = false
    var bare = false
    var speed: Float
}

struct PCEmitter { let group: String; let layer: Int; let geo: MeshData }

struct PCLabelSpec {
    let key: String
    var group: String?
    let pos: V3
    let rot: V3
    let w: Float, h: Float
    var skip = false
}

struct PCDrive { let x: Float, y: Float, w: Float, h: Float, top: Float }

struct PCGpu {
    var x0: Float = 0.012, len: Float = 0.3, top: Float, thick: Float = 0.057, z0: Float, tall: Float = 0.126
    var x1: Float = 0, bot: Float = 0, z1: Float = 0, xm: Float = 0, zm: Float = 0
}

/// What the skin must animate, light or dress.
struct PCParts {
    var board = V3.zero
    var emitters: [PCEmitter] = []
    var labels: [PCLabelSpec] = []
    var lampsWhite: [V3] = []
    var lampRam = V3.zero
    var lampGpu = V3.zero
    var grommets: [(Float, Float)] = []
    var ssds: [PCDrive] = []
    var display = (pos: V3.zero, w: Float(0), h: Float(0))
    var activity = V3.zero
    var fans: [PCFan] = []
    var gpu = PCGpu(top: 0, z0: 0)
}

/// Builds the whole machine into `batch`. `L` is the chamber in design metres.
func pcBuildComputer(_ batch: Batch, _ L: PCLayout) -> PCParts {
    var out = PCParts()
    let b = batch
    let BOARD = PCBoard.self
    let bx: Float = 0.034, by: Float = 0.022, zb = BOARD.standoff + BOARD.thick // the board's corner, and its top face
    out.board = V3(bx, by, zb)
    /// Board coordinates to design space.
    func B(_ x: Float, _ y: Float, _ z: Float = 0) -> V3 { V3(bx + x, by + y, zb + z) }
    func onBoard(_ key: String, _ geo: MeshData, _ x: Float, _ y: Float, _ z: Float = 0, _ rz: Float = 0) {
        b.add(key, at(geo, bx + x, by + y, zb + z, 0, 0, rz))
    }
    func atV(_ geo: MeshData, _ p: V3) -> MeshData { at(geo, p.x, p.y, p.z) }

    // ----- The case -----
    let t: Float = 0.0015
    b.add("paint", at(box(L.w + 0.02, L.h + 0.02, t), L.w / 2, L.h / 2, -t / 2))          // the motherboard tray
    b.add("paint", at(box(t, L.h + 0.02, L.d + 0.01), -t / 2, L.h / 2, L.d / 2))           // rear
    b.add("paint", at(box(t, L.h + 0.02, L.d + 0.01), L.w + t / 2, L.h / 2, L.d / 2))      // front
    b.add("paint", at(box(L.w + 0.02, t, L.d + 0.01), L.w / 2, -t / 2, L.d / 2))           // the shroud's top
    b.add("paint", at(box(L.w + 0.02, t, L.d + 0.01), L.w / 2, L.h + t / 2, L.d / 2))      // top
    // Perforated panels: the vent in the shroud under the graphics card, and the top panel over the top fans.
    b.add("mesh", at(box(0.26, 0.0008, 0.11), 0.17, 0.0004, 0.085))
    b.add("mesh", at(box(min(0.3, L.w - 0.08), 0.0008, 0.13), 0.2, L.h - 0.0004, 0.1))
    // The rear wall: a recess for the I/O shield, and the expansion-slot covers.
    b.add("steel", at(rbox(0.0012, 0.158, 0.046, 0.0005), 0.0006, by + BOARD.io.y, 0.03))
    for i in 0..<2 { b.add("mesh", at(rbox(0.001, 0.0185, 0.118, 0.0004), 0.0006, by + BOARD.pcieY[3] - 0.0203 * Float(i), 0.069)) } // the card takes the upper three
    // Right of the board: two rubber grommets for the cables, and two SSDs on the tray.
    let rightGap = L.w - (bx + BOARD.w)
    let gromX = bx + BOARD.w + 0.024
    out.grommets = [(gromX, 0.205), (gromX, 0.075)]
    for (x, y) in out.grommets {
        b.add("rubber", at(rbox(0.024, 0.078, 0.004, 0.0018), x, y, 0.0015))
        b.add("void", at(rbox(0.012, 0.064, 0.0045, 0.002), x, y, 0.0016))
    }
    out.ssds = []
    if rightGap > 0.16 {
        let sx = gromX + 0.07
        for y: Float in [0.215, 0.1] {
            out.ssds.append(PCDrive(x: sx, y: y, w: 0.07, h: 0.1, top: 0.008))
            b.add("aluDark", at(rbox(0.07, 0.1, 0.007, 0.0012), sx, y, 0.0045))
            out.labels.append(PCLabelSpec(key: "ssd", pos: V3(sx, y, 0.00815), rot: .zero, w: 0.062, h: 0.09))
            for (dx, dy) in [(Float(-0.029), Float(-0.043)), (0.029, -0.043), (-0.029, 0.043), (0.029, 0.043)] {
                b.add("steel", at(post(0.0022, 0.0012, 12), sx + dx, y + dy, 0.0082))
            }
        }
    }
    // Where the graphics card's power cables come up through the shroud.
    let gpuGrom = V3(min(L.w - 0.07, bx + BOARD.w + 0.012), 0, 0.15)
    b.add("rubber", at(rbox(0.07, 0.004, 0.026, 0.0018), gpuGrom.x, 0.0015, gpuGrom.z))
    b.add("void", at(rbox(0.058, 0.0045, 0.013, 0.002), gpuGrom.x, 0.0016, gpuGrom.z))

    // ----- The motherboard: the board itself is a separate mesh (it has its own painted maps) -----
    b.add("void", at(box(BOARD.w, BOARD.h, BOARD.thick * 0.9), bx + BOARD.w / 2, by + BOARD.h / 2, BOARD.standoff + BOARD.thick * 0.45))
    for (hx, hy) in BOARD.holes {
        b.add("brass", at(post(0.0028, BOARD.standoff, 6), bx + hx, by + hy, BOARD.standoff / 2))
        let head = Geometry.sphere(radius: 0.003, widthSegments: 16, heightSegments: 8, phiStart: 0, phiLength: TAU, thetaStart: 0, thetaLength: HALF_PI)
            .rotatedX(HALF_PI).scaled(1, 1, 0.45)
        onBoard("steel", head, hx, hy, 0)
    }

    // The socket's retention frame (the processor itself is under the cooler).
    let cpu = BOARD.cpu
    for (dx, dy, w, h) in [(Float(0), Float(0.027), Float(0.062), Float(0.008)), (0, -0.027, 0.062, 0.008), (0.027, 0, 0.008, 0.046), (-0.027, 0, 0.008, 0.046)] {
        onBoard("steel", rbox(w, h, 0.004, 0.0008), cpu.x + dx, cpu.y + dy, 0.002)
    }

    // Heatsinks over the voltage regulators: a block with fins milled across it.
    func heatsink(_ o: PCBox, _ tall: Float, _ alongY: Bool) {
        onBoard("aluDark", rbox(o.w, o.h, tall * 0.5, 0.0012), o.x, o.y, tall * 0.25)
        let n = Int(((alongY ? o.h : o.w) / 0.0042).rounded())
        for i in 0..<n {
            let f = (Float(i) + 0.5) / Float(n) - 0.5
            let g = alongY ? rbox(o.w, 0.0023, tall * 0.56, 0.0004) : rbox(0.0023, o.h, tall * 0.56, 0.0004)
            onBoard("aluDark", g, o.x + (alongY ? 0 : f * o.w), o.y + (alongY ? f * o.h : 0), tall * 0.72)
        }
    }
    heatsink(BOARD.vrmLeft, 0.03, true)
    heatsink(BOARD.vrmTop, 0.026, false)

    // The shroud over the rear I/O ports, with a light bar let into its edge.
    let io = BOARD.io
    onBoard("plastic", rbox(io.w, io.h, 0.04, 0.003), io.x, io.y, 0.02)
    out.emitters.append(PCEmitter(group: "board", layer: 0, geo: atV(rbox(0.0028, io.h * 0.86, 0.0016, 0.0006), B(io.x + io.w / 2 - 0.004, io.y, 0.0403))))
    out.labels.append(PCLabelSpec(key: "io", pos: B(io.x - 0.003, io.y, 0.0402), rot: V3(0, 0, HALF_PI), w: 0.12, h: 0.014))

    // Polymer capacitors and chokes: the regulators' output filter, in rows beside each heatsink.
    func cap(_ x: Float, _ y: Float) {
        onBoard("capBody", post(0.004, 0.0085, 20), x, y, 0.00425)
        onBoard("steel", post(0.0038, 0.0006, 20), x, y, 0.0088)
    }
    func choke(_ x: Float, _ y: Float) { onBoard("ferrite", rbox(0.0085, 0.0085, 0.0062, 0.0012), x, y, 0.0031) }
    for i in 0..<9 { cap(0.0655, 0.1225 + Float(i) * 0.0114); choke(0.0765, 0.1225 + Float(i) * 0.0114) }
    for i in 0..<8 { cap(0.068 + Float(i) * 0.0108, 0.2105); if i > 0 { choke(0.068 + Float(i) * 0.0108, 0.2) } }
    // The audio section's gold capacitors, bottom left.
    for i in 0..<8 {
        let x = 0.011 + Float(i % 2) * 0.009, y = 0.014 + Float(i / 2) * 0.0105
        onBoard("gold", post(0.0032, 0.0075, 16), x, y, 0.00375)
        onBoard("steel", post(0.003, 0.0005, 16), x, y, 0.0078)
    }

    // Memory: four slots, four sticks. Each stick is a board in an aluminium jacket with a light bar on top.
    let ramMid = (BOARD.ramY[0] + BOARD.ramY[1]) / 2, ramLen = BOARD.ramY[1] - BOARD.ramY[0]
    for (i, x) in BOARD.ramX.enumerated() {
        onBoard("slot", rbox(0.0074, ramLen + 0.008, 0.0075, 0.0006), x, ramMid, 0.00375)
        onBoard("slotLight", rbox(0.0086, 0.0075, 0.0105, 0.0008), x, BOARD.ramY[1] + 0.0052, 0.0052) // the latch
        onBoard("void", box(0.0013, 0.1335, 0.03), x, ramMid, 0.0075 + 0.015)
        onBoard("aluDark", rbox(0.0066, 0.1335, 0.033, 0.0009), x, ramMid, 0.012 + 0.0165)
        // Milled grooves along each jacket: two bright rails.
        for dz: Float in [0.012, 0.03] { onBoard("aluminium", rbox(0.0069, 0.1335 * 0.94, 0.0014, 0.0004), x, ramMid, 0.0075 + dz) }
        out.emitters.append(PCEmitter(group: "ram", layer: 1, geo: atV(rbox(0.0058, 0.1315, 0.0075, 0.0022), B(x, ramMid, 0.0452 + 0.00375))))
        out.labels.append(PCLabelSpec(key: "ram", pos: B(x + 0.00335, ramMid, 0.03), rot: V3(0, HALF_PI, HALF_PI), w: 0.06, h: 0.012, skip: i < 3))
    }
    // Well above the sticks: a lamp just over them threw the last stick's shadow, hard-edged, right across the board.
    out.lampRam = B((BOARD.ramX[0] + BOARD.ramX[3]) / 2, ramMid, 0.1)

    // Expansion slots: the two long ones wear steel armour.
    let slotMid = (BOARD.pcieX[0] + BOARD.pcieX[1]) / 2, slotLen = BOARD.pcieX[1] - BOARD.pcieX[0]
    for (i, y) in BOARD.pcieY.enumerated() {
        let long = i != 1, len = long ? slotLen : 0.025, x = long ? slotMid : BOARD.pcieX[0] + 0.0125
        onBoard(long && i != 3 ? "steel" : "slot", rbox(len, 0.0078, 0.011, 0.0007), x, y, 0.0055)
        onBoard("void", box(len - 0.004, 0.0019, 0.0112), x, y, 0.0056)
        if long { onBoard("slotLight", rbox(0.006, 0.009, 0.0125, 0.0008), BOARD.pcieX[1] + 0.003, y, 0.00625) } // the latch
    }

    // M.2 heatsinks and the chipset's.
    for m in BOARD.m2 {
        onBoard("aluminium", rbox(m.w, m.h, 0.0048, 0.0012), m.x, m.y, 0.0034)
        out.labels.append(PCLabelSpec(key: "m2", pos: B(m.x, m.y, 0.0059), rot: .zero, w: m.w * 0.9, h: m.h * 0.7))
    }
    let ch = BOARD.chipset
    onBoard("aluDark", rbox(ch.w, ch.h, 0.011, 0.0025), ch.x, ch.y, 0.0055)
    out.labels.append(PCLabelSpec(key: "chipset", pos: B(ch.x, ch.y, 0.0111), rot: .zero, w: ch.w * 0.86, h: ch.h * 0.86))
    out.emitters.append(PCEmitter(group: "board", layer: 0, geo: atV(rbox(ch.w * 0.9, 0.0016, 0.0012, 0.0005), B(ch.x, ch.y - ch.h / 2 + 0.006, 0.0111))))

    // Power and data connectors on the board's edges.
    let atx = BOARD.atx24, eps = BOARD.eps, sata = BOARD.sata
    onBoard("slotLight", rbox(atx.w, atx.h, 0.0135, 0.0007), atx.x, atx.y, 0.00675)
    onBoard("slotLight", rbox(eps.w, eps.h, 0.0135, 0.0007), eps.x, eps.y, 0.00675)
    onBoard("slot", rbox(sata.w, sata.h, 0.017, 0.0008), sata.x, sata.y, 0.0085)
    for i in 0..<4 { b.add("void", atV(box(0.0012, 0.0105, 0.0035), B(sata.x + sata.w / 2, sata.y - 0.021 + Float(i) * 0.014, 0.0045 + Float(i % 2) * 0.007))) }
    // The clock battery in its holder.
    let bat = BOARD.battery
    onBoard("slot", post(bat.r + 0.0015, 0.004, 28), bat.x, bat.y, 0.002)
    onBoard("steel", post(bat.r, 0.0034, 36), bat.x, bat.y, 0.0036)
    // Pin headers: a plastic shroud and a comb of gold pins.
    func header(_ x: Float, _ y: Float, _ cols: Int, _ rows: Int = 2) {
        onBoard("slot", rbox(Float(cols) * 0.00254 + 0.001, Float(rows) * 0.00254 + 0.001, 0.0027, 0.0004), x, y, 0.00135)
        for c in 0..<cols {
            for r in 0..<rows {
                onBoard("gold", box(0.00064, 0.00064, 0.0062), x + (Float(c) - Float(cols - 1) / 2) * 0.00254, y + (Float(r) - Float(rows - 1) / 2) * 0.00254, 0.0056)
            }
        }
    }
    header(0.27, 0.0095, 10); header(0.232, 0.0095, 10); header(0.02, 0.0062, 5); header(0.202, 0.0062, 4, 1); header(0.156, 0.0062, 4, 1)
    for x in [cpu.x + 0.024, cpu.x + 0.04, cpu.x + 0.056] { header(x, 0.2362, 4, 1) }

    // The debug display (two seven-segment digits) by the top edge, and the drive-activity light by the
    // front-panel header. PCLife.swift decides what they show.
    let dbg = (x: Float(0.262), y: Float(0.2235), w: Float(0.0165), h: Float(0.0125), tall: Float(0.0075))
    onBoard("slot", rbox(dbg.w, dbg.h, dbg.tall, 0.0006), dbg.x, dbg.y, dbg.tall / 2)
    out.display = (B(dbg.x, dbg.y, dbg.tall + 0.00006), dbg.w * 0.9, dbg.h * 0.86)
    out.activity = B(0.2895, 0.0125, 0.0005)

    // ----- The processor's tower cooler -----
    let cx = bx + cpu.x, cy = by + cpu.y
    let fin = (w: Float(0.048), h: Float(0.124), z0: zb + 0.038, pitch: Float(0.002), n: 60)
    let finTop = fin.z0 + fin.pitch * Float(fin.n)
    b.add("nickel", at(rbox(0.042, 0.042, 0.009, 0.0012), cx, cy, zb + 0.0085))           // the cold plate
    b.add("steel", at(rbox(0.086, 0.011, 0.0035, 0.001), cx, cy, zb + 0.0148))            // the mounting bar
    for s: Float in [-1, 1] {
        b.add("steel", at(post(0.0034, 0.011, 12), cx + s * 0.037, cy, zb + 0.012))
        b.add("nickel", at(post(0.0021, 0.016, 10), cx + s * 0.037, cy, zb + 0.01))
    }
    for i in 0..<fin.n { b.add("aluminium", at(box(fin.w, fin.h, 0.00042), cx, cy, fin.z0 + Float(i) * fin.pitch)) }
    b.add("aluDark", at(rbox(fin.w + 0.001, fin.h + 0.001, 0.0032, 0.0012), cx, cy, finTop + 0.0016))
    out.labels.append(PCLabelSpec(key: "cooler", pos: V3(cx, cy, finTop + 0.00335), rot: V3(0, 0, HALF_PI), w: 0.1, h: 0.04))
    // Six heat pipes: up through the fins on both sides, down and through the cold plate.
    for i in 0..<6 {
        let y = (Float(i) - 2.5) * 0.019, yb = (Float(i) - 2.5) * 0.0062, xa = 0.0105 + Float(i % 2) * 0.0085
        var pts: [V3] = []
        for s: Float in [-1, 1] {
            let leg = [V3(s * xa, y, finTop - zb + 0.002), V3(s * xa, y, 0.034), V3(s * xa * 0.92, (y + yb) / 2, 0.021), V3(s * 0.004, yb, 0.0115)]
            pts += s < 0 ? leg : leg.reversed()
        }
        let curve = Curve3(pts.map { V3(cx + $0.x, cy + $0.y, zb + $0.z) }, kind: .centripetal)
        b.add("nickel", Geometry.tube(curve, tubularSegments: 72, radius: 0.003, radialSegments: 12))
        for s: Float in [-1, 1] {
            b.add("nickel", at(Geometry.sphere(radius: 0.0031, widthSegments: 14, heightSegments: 8).scaled(1, 1, 0.9), cx + s * xa, cy + y, finTop + 0.0036))
        }
    }
    // Its fan, clipped to the side that faces the front of the case.
    let fanZ = fin.z0 + (finTop - fin.z0) / 2
    out.fans = [PCFan(size: 0.12, pos: V3(cx + fin.w / 2 + 0.0128, cy, fanZ), rot: V3(0, HALF_PI, 0), ring: false, speed: 1.15)]

    // ----- Case fans -----
    out.fans.append(PCFan(size: 0.12, pos: V3(0.0128, cy, 0.1), rot: V3(0, HALF_PI, 0), ring: true, speed: 1))                       // rear exhaust
    for y: Float in [0.086, 0.224] { out.fans.append(PCFan(size: 0.12, pos: V3(L.w - 0.0128, y, 0.1), rot: V3(0, -HALF_PI, 0), ring: true, speed: 0.9)) } // front intake
    for x: Float in [0.115, 0.25] where x + 0.07 < L.w {
        out.fans.append(PCFan(size: 0.12, pos: V3(x, L.h - 0.0128, 0.1), rot: V3(HALF_PI, 0, 0), ring: true, speed: 0.95)) // top exhaust
    }

    // ----- The graphics card -----
    var g = PCGpu(top: by + BOARD.pcieY[0] + 0.006, z0: zb + 0.0015)
    g.x1 = g.x0 + g.len; g.bot = g.top - g.thick; g.z1 = g.z0 + g.tall; g.xm = (g.x0 + g.x1) / 2; g.zm = (g.z0 + g.z1) / 2
    out.gpu = g
    b.add("aluDark", at(rbox(g.len, 0.0026, g.tall, 0.001), g.xm, g.top - 0.0013, g.zm))                  // the backplate
    out.labels.append(PCLabelSpec(key: "backplate", pos: V3(g.xm, g.top + 0.00015, g.zm), rot: V3(-HALF_PI, 0, 0), w: g.len * 0.94, h: g.tall * 0.9))
    b.add("void", at(box(g.len - 0.012, 0.0016, g.tall - 0.01), g.xm, g.top - 0.0036, g.zm - 0.002))      // its board
    b.add("gold", at(box(0.082, 0.0012, 0.0055), bx + slotMid, g.top - 0.0036, g.z0 - 0.0012))            // the edge connector
    // The fin stack: plates across the card, seen edge-on from the side panel between the backplate and the shroud.
    let fins = Int(((g.len - 0.03) / 0.0021).rounded(.down))
    for i in 0..<fins { b.add("aluminium", at(box(0.0005, 0.034, g.tall - 0.012), g.x0 + 0.015 + Float(i) * 0.0021, g.top - 0.0225, g.zm)) }
    for z in [g.z0 + 0.03, g.z0 + 0.062, g.z0 + 0.094] {
        b.add("nickel", at(Geometry.cylinder(top: 0.003, bottom: 0.003, height: g.len - 0.03, radialSegments: 10).rotatedZ(HALF_PI), g.xm, g.top - 0.023, z))
    }
    // The shroud: the underside with three fan openings, a rail along the side panel's edge, and the end caps.
    let under = Shape2()
    let hw = g.len / 2, hd = g.tall / 2
    under.moveTo(-hw, -hd); under.lineTo(hw, -hd); under.lineTo(hw, hd); under.lineTo(-hw, hd)
    let gpuFans: [Float] = [-0.098, 0, 0.098]
    for fx in gpuFans { under.holes.append(Path2().absarc(fx, 0, 0.0455, 0, TAU, true)) }
    b.add("plastic", at(Geometry.extrude([under], depth: 0.014, curveSegments: 48, bevelThickness: 0.0008, bevelSize: 0.0008, bevelSegments: 2),
                        g.xm, g.bot + 0.0148, g.zm, HALF_PI, 0, 0))
    b.add("plastic", at(rbox(g.len, 0.018, 0.004, 0.0015), g.xm, g.bot + 0.009, g.z1 - 0.002))
    b.add("plastic", at(rbox(g.len, 0.0075, 0.004, 0.0012), g.xm, g.top - 0.0064, g.z1 - 0.002))
    b.add("plastic", at(rbox(0.007, g.thick, g.tall, 0.002), g.x1 - 0.0035, g.top - g.thick / 2, g.zm))
    b.add("steel", at(rbox(0.0012, 0.041, g.tall - 0.004, 0.0005), 0.0018, g.top - 0.0165, g.zm + 0.002))     // the bracket on the rear wall
    b.add("plastic", at(rbox(0.011, g.thick - 0.006, g.tall - 0.01, 0.0015), g.x0 - 0.0045, g.top - g.thick / 2, g.zm))
    for fx in gpuFans {
        out.fans.append(PCFan(size: 0.092, pos: V3(g.xm + fx, g.bot + 0.0085, g.zm), rot: V3(HALF_PI, 0, 0), bare: true, speed: 1.3))
        b.add("plastic", at(Geometry.cylinder(top: 0.017, bottom: 0.017, height: 0.004, radialSegments: 28), g.xm + fx, g.bot + 0.0165, g.zm))
    }
    // Lights: the name along the side-panel edge, and a strip under the card that lights the shroud below it.
    out.labels.append(PCLabelSpec(key: "gpuLogo", group: "gpu", pos: V3(g.x0 + 0.105, g.top - 0.0215, g.z1 + 0.0002), rot: .zero, w: 0.15, h: 0.021))
    out.emitters.append(PCEmitter(group: "gpu", layer: 0, geo: at(rbox(0.094, 0.0018, 0.0012, 0.0005), g.x1 - 0.062, g.top - 0.0215, g.z1 + 0.0002)))
    out.emitters.append(PCEmitter(group: "gpu", layer: 1, geo: at(rbox(g.len * 0.86, 0.0016, 0.0032, 0.0006), g.xm, g.bot - 0.0004, g.z1 - 0.007)))
    out.lampGpu = V3(g.xm, g.bot - 0.004, g.z1 - 0.012)
    // Power: two 8-pin sockets on the edge that faces the side panel, and their cables.
    let plugs = [g.x1 - 0.058, g.x1 - 0.034]
    for (i, px) in plugs.enumerated() {
        b.add("slot", at(rbox(0.0195, 0.0098, 0.012, 0.0008), px, g.top - 0.0105, g.z1 - 0.003))
        b.add("slot", at(rbox(0.0185, 0.0092, 0.014, 0.0008), px, g.top - 0.0105, g.z1 + 0.008))
        let gx = gpuGrom.x - 0.014 + Float(i) * 0.028
        let path = [V3(px, g.top - 0.0105, g.z1 + 0.013), V3(px, g.top - 0.0105, g.z1 + 0.03), V3((px + gx) / 2, g.top - 0.03, g.z1 + 0.046),
                    V3(gx, g.bot * 0.55, gpuGrom.z + 0.02), V3(gx, 0.02, gpuGrom.z + 0.002), V3(gx, -0.004, gpuGrom.z)]
        b.add("weave", pcWireBundle(path, 4, 2, 0.0043, 0.0018, V3(1, 0, 0)))
    }

    // ----- The main power cables -----
    // 24-pin: out of its plug toward the glass, over and down into the upper grommet.
    onBoard("slot", rbox(atx.w - 0.0006, atx.h - 0.0006, 0.014, 0.0007), atx.x, atx.y, 0.0135 + 0.0065)
    let a0 = B(atx.x, atx.y, 0.027), gr = out.grommets[0]
    b.add("weave", pcWireBundle([a0, V3(a0.x, a0.y, a0.z + 0.02), V3(a0.x + 0.012, a0.y + 0.006, a0.z + 0.036), V3(gr.0 - 0.002, gr.1 - 0.004, 0.05),
                                 V3(gr.0, gr.1, 0.02), V3(gr.0, gr.1, -0.004)], 12, 2, 0.0043, 0.0018, V3(0, 1, 0)))
    // 8-pin processor power: up from the board's top-left corner and away over the top edge of the tray.
    onBoard("slot", rbox(eps.w - 0.0006, eps.h - 0.0006, 0.014, 0.0007), eps.x, eps.y, 0.0135 + 0.0065)
    let e0 = B(eps.x, eps.y, 0.027), ey = min(L.h - 0.012, by + BOARD.h + 0.024)
    b.add("rubber", at(rbox(0.036, 0.016, 0.004, 0.0018), e0.x, ey, 0.0015))
    b.add("void", at(rbox(0.026, 0.008, 0.0045, 0.002), e0.x, ey, 0.0016))
    b.add("weave", pcWireBundle([e0, V3(e0.x, e0.y, e0.z + 0.012), V3(e0.x, e0.y + 0.012, e0.z + 0.018), V3(e0.x, ey, 0.02), V3(e0.x, ey, -0.004)],
                                4, 2, 0.0043, 0.0018, V3(1, 0, 0)))

    // ----- The case's own light: a strip along the top edge behind the glass -----
    out.emitters.append(PCEmitter(group: "white", layer: 1, geo: at(rbox(L.w - 0.07, 0.0022, 0.005, 0.001), L.w / 2, L.h - 0.0018, L.d - 0.012)))
    // A strip is a line of light and a lamp is a point: two lamps along it give each shadow two soft steps (each lamp costs every pixel).
    out.lampsWhite = [0.27, 0.73].map { (f: Float) in V3(L.w * f, L.h - 0.012, L.d - 0.02) }
    return out
}
