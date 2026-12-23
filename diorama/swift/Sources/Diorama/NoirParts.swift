import Foundation
import simd

// Diorama — the office, as geometry (noirparts.js).
//
// Built in the room's own metres: x to the right from the left wall, y up from the floor, z from the back
// wall (0) toward the glass you look through (R.d). The skin scales it to a 1:10 miniature that fills the
// window. The room is a corner office: its back-left corner is cut off by a wall at 45 degrees with the door
// in it, so the door's frosted glass half-faces you. The back wall has the pinboard and the window; the desk
// stands in front of the window, the filing cabinets on the left, the bookcase and the safe on the right.
//
// buildRoom() is everything that never moves. buildNight() is what a given night adds or rearranges: the
// state of the desk, the drawers, the chair, the safe, the coat stand.

private let HALF_PI = Float.pi / 2, S2 = Float(0.5).squareRoot()
private let PANE = (w: Float(NoirPrint.PANE.w), h: Float(NoirPrint.PANE.h), y: Float(NoirPrint.PANE.y))
private let BOARD_SIZE = (w: Float(NoirPrint.BOARD_SIZE.w), h: Float(NoirPrint.BOARD_SIZE.h))

/// A cylinder standing along y.
private func cyl(_ r: Float, _ h: Float, _ seg: Int = 20, _ top: Float? = nil) -> MeshData {
    Geometry.cylinder(top: top ?? r, bottom: r, height: h, radialSegments: seg)
}
private func ball(_ r: Float, _ seg: Int = 16) -> MeshData { Geometry.sphere(radius: r, widthSegments: seg, heightSegments: max(6, seg >> 1)) }
/// `at` with the place as one vector (the web's `at(geo, ...P.onChamfer(...), rx, ry, rz)`).
private func at(_ geo: MeshData, _ p: V3, _ rx: Float = 0, _ ry: Float = 0, _ rz: Float = 0) -> MeshData { at(geo, p.x, p.y, p.z, rx, ry, rz) }

/// three.js's `BoxGeometry(width, height, depth, widthSegments, heightSegments, depthSegments)`: the engine's
/// has one count for every edge, and a blind's slat wants 36 along its length only.
private func segBox(_ width: Float, _ height: Float, _ depth: Float, _ ws: Int, _ hs: Int, _ ds: Int) -> MeshData {
    var m = MeshData()
    // (u axis, v axis, w axis, udir, vdir, width, height, depth, gridX, gridY) per face, in three.js's order.
    let faces: [(Int, Int, Int, Float, Float, Float, Float, Float, Int, Int)] = [
        (2, 1, 0, -1, -1, depth, height, width, ds, hs), (2, 1, 0, 1, -1, depth, height, -width, ds, hs),
        (0, 2, 1, 1, 1, width, depth, height, ws, ds), (0, 2, 1, 1, -1, width, depth, -height, ws, ds),
        (0, 1, 2, 1, -1, width, height, depth, ws, hs), (0, 1, 2, -1, -1, width, height, -depth, ws, hs),
    ]
    for (u, v, w, udir, vdir, fw, fh, fd, gx, gy) in faces {
        let base = UInt32(m.positions.count)
        for iy in 0...gy {
            let y = Float(iy) * fh / Float(gy) - fh / 2
            for ix in 0...gx {
                let x = Float(ix) * fw / Float(gx) - fw / 2
                var p = V3.zero, n = V3.zero
                p[u] = x * udir; p[v] = y * vdir; p[w] = fd / 2
                n[w] = fd > 0 ? 1 : -1
                m.positions.append(p); m.normals.append(n)
                m.uvs.append(V2(Float(ix) / Float(gx), 1 - Float(iy) / Float(gy)))
            }
        }
        let row = UInt32(gx + 1)
        for iy in 0..<UInt32(gy) {
            for ix in 0..<UInt32(gx) {
                let a = base + ix + row * iy, b = base + ix + row * (iy + 1), c = base + ix + 1 + row * (iy + 1), d = base + ix + 1 + row * iy
                m.indices += [a, b, d, b, c, d]
            }
        }
    }
    return m
}

/// Collects one object's pieces in its own frame, then places them all in a batch at once.
private final class Kit {
    private var list: [(String, MeshData)] = []
    @discardableResult func add(_ key: String, _ geo: MeshData, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0, _ rx: Float = 0, _ ry: Float = 0, _ rz: Float = 0) -> Kit {
        list.append((key, at(geo, x, y, z, rx, ry, rz)))
        return self
    }
    func into(_ b: Batch, _ x: Float = 0, _ y: Float = 0, _ z: Float = 0, _ rx: Float = 0, _ ry: Float = 0, _ rz: Float = 0) {
        for (key, geo) in list { b.add(key, at(geo, x, y, z, rx, ry, rz)) }
    }
    func into(_ b: Batch, _ p: V3, _ rx: Float = 0, _ ry: Float = 0, _ rz: Float = 0) { into(b, p.x, p.y, p.z, rx, ry, rz) }
}

enum NoirParts {
    static let ROOM = (h: Float(3.0), d: Float(4.0), minW: Float(5.2), chamfer: Float(1.3))

    /// The room's size in its own metres.
    struct Size { let w: Float, h: Float, d: Float }

    /// Everything that depends on the room's width, worked out once.
    struct Plan {
        let C: Float
        let win: (x0: Float, x1: Float, y0: Float, y1: Float, cx: Float, cy: Float)
        let board: (x: Float, y: Float)
        let desk: (x: Float, z: Float, top: Float, w: Float, d: Float)
        let door: (hinge: V3, ry: Float, w: Float, h: Float)
        let cabinets: [Float]
        let safe: (x: Float, z: Float, ry: Float)
        let bookcase: (z: Float, _: Void)
        let stand: (x: Float, z: Float)
        let fan: V3
        let lamp: V3, phone: V3, clock: V3

        init(_ R: Size) {
            let C = ROOM.chamfer, wx1 = R.w - 0.55, wx0 = wx1 - 1.8
            self.C = C
            win = (wx0, wx1, 0.85, 2.55, (wx0 + wx1) / 2, 1.7)
            board = (C + 0.15 + BOARD_SIZE.w / 2, 1.62)
            desk = ((wx0 + wx1) / 2 - 0.35, 1.9, 0.78, 1.7, 0.85)
            door = (V3(C / 2 - 0.47 * S2, 0.012, C / 2 + 0.41 * S2), .pi / 4, 0.88, 2.06) // lx -0.44, lz -0.03
            cabinets = [1.78, 2.27]
            safe = (R.w - 0.58, 3.02, -HALF_PI + 0.9)
            bookcase = (1.3, ())
            stand = (0.42, 3.25)
            fan = V3(R.w / 2, R.h - 0.3, 2.1)
            lamp = V3(desk.x - 0.52, desk.top, desk.z + 0.08)
            phone = V3(desk.x + 0.62, desk.top, desk.z + 0.12)
            clock = V3(board.x, 2.48, 0.03)
        }

        /// A point in the safe's own frame (it stands cornerwise, its door toward the middle of the room).
        func onSafe(_ lx: Float, _ y: Float, _ lz: Float) -> V3 {
            V3(safe.x + lx * cos(safe.ry) + lz * sin(safe.ry), 0.05 + y, safe.z - lx * sin(safe.ry) + lz * cos(safe.ry))
        }
        /// The coat stand's four upper arms: the angle each points at, and where its knob is.
        func hookAngle(_ i: Int) -> Float { 0.35 + Float(i) * HALF_PI }
        func hook(_ i: Int) -> V3 {
            let a = hookAngle(i), r = 0.02 + sin(Float(0.9)) * 0.22
            return V3(stand.x + cos(a) * r, 1.62 + cos(Float(0.9)) * 0.22, stand.z - sin(a) * r)
        }
        /// A point on the angled wall: lx along it from its middle, lz out of it into the room.
        func onChamfer(_ lx: Float, _ y: Float, _ lz: Float) -> V3 { V3(C / 2 + (lx + lz) * S2, y, C / 2 + (lz - lx) * S2) }
    }

    static func plan(_ R: Size) -> Plan { Plan(R) }

    /// A flat printed thing: which painting, where, how it is turned (YXZ), how big.
    struct Print {
        let key: String
        let pos: V3, rot: V3
        let w: Float, h: Float
        var round = false
        var metal = false
    }

    /// A part that gives light: which of the skin's glowing materials it takes.
    struct Glow { let group: String; let geo: MeshData }

    struct Room {
        let plan: Plan
        var prints: [Print] = []
        var glow: [Glow] = []
        var glass = (pos: V3.zero, w: Float(0), h: Float(0))
        var board = (pos: V3.zero, w: Float(0), h: Float(0))
        var boardLight = V3.zero
        var clock = V3.zero
        var calendar = (pos: V3.zero, rot: V3.zero, w: Float(0), h: Float(0))
        /// Where a note can be knifed to the desk's front.
        var panel = V3.zero
        var lampLight = V3.zero
        /// x, y, z and its turn about y.
        var handset = V4.zero
        var ashtray = V3.zero
        var hole = V3.zero
    }

    struct Night {
        var prints: [Print] = []
        var glow: [Glow] = []
        var gem: V3?
        var smoke: V3?
        var envelope: (from: V3, to: V3, ry: Float)?
    }

    // ---------------------------------------------------------------------------------------------------------
    // Furniture, each in its own frame with its front toward +z
    // ---------------------------------------------------------------------------------------------------------

    private static func woodenChair() -> Kit {
        let k = Kit()
        k.add("wood", rbox(0.44, 0.04, 0.44, 0.012), 0, 0.46, 0)
        for (x, z) in [(Float(-0.19), Float(0.19)), (0.19, 0.19)] { k.add("wood", cyl(0.02, 0.45, 10, 0.024), x, 0.225, z) }
        for x in [Float(-0.19), 0.19] { k.add("wood", cyl(0.02, 0.98, 10, 0.022), x, 0.49, -0.2, -0.06) }
        k.add("wood", rbox(0.42, 0.11, 0.022, 0.008), 0, 0.92, -0.225, -0.06)
        k.add("wood", rbox(0.42, 0.05, 0.02, 0.008), 0, 0.72, -0.212, -0.06)
        for y in [Float(0.16), 0.3] { k.add("wood", cyl(0.011, 0.38, 8), 0, y, 0.19, 0, 0, HALF_PI) }
        return k
    }

    private static func swivelChair() -> Kit {
        let k = Kit()
        k.add("leather", rbox(0.52, 0.1, 0.5, 0.04), 0, 0.5, 0)
        k.add("leather", rbox(0.5, 0.62, 0.09, 0.04), 0, 0.9, -0.25, -0.14)
        for x in [Float(-0.27), 0.27] {
            k.add("wood", rbox(0.05, 0.035, 0.36, 0.012), x, 0.72, -0.02); k.add("wood", cyl(0.016, 0.2, 8), x, 0.61, 0.12); k.add("wood", cyl(0.016, 0.2, 8), x, 0.61, -0.16)
        }
        k.add("steel", cyl(0.028, 0.3, 14), 0, 0.3, 0)
        for i in 0..<4 {
            let a = Float(i) * HALF_PI + 0.4
            k.add("wood", rbox(0.3, 0.035, 0.05, 0.012), cos(a) * 0.15, 0.1, sin(a) * 0.15, 0, -a, 0); k.add("bakelite", ball(0.03, 10), cos(a) * 0.3, 0.035, sin(a) * 0.3)
        }
        return k
    }

    /// A filing cabinet's body; its drawers come with the night.
    private static func cabinet() -> Kit {
        let k = Kit(), w: Float = 0.46, h: Float = 1.32, d: Float = 0.62, t: Float = 0.012
        k.add("cabinet", box(t, h, d), -w / 2 + t / 2, h / 2, 0); k.add("cabinet", box(t, h, d), w / 2 - t / 2, h / 2, 0)
        k.add("cabinet", box(w, t, d), 0, h - t / 2, 0); k.add("cabinet", box(w, 0.06, d), 0, 0.03, 0); k.add("cabinet", box(w, h, t), 0, h / 2, -d / 2 + t / 2)
        k.add("void", box(w - 0.03, h - 0.08, 0.004), 0, h / 2 + 0.02, d / 2 - 0.05)
        return k
    }
    /// One drawer, pulled out by `pull` metres. `row` 0 is the bottom.
    private static func drawer(_ k: Kit, _ row: Int, _ pull: Float) {
        let y = 0.085 + Float(row) * 0.305 + 0.145, z0: Float = 0.31
        if pull > 0.01 {
            k.add("cabinet", box(0.4, 0.24, pull), 0, y - 0.01, z0 + pull / 2 - 0.01)
            k.add("void", box(0.37, 0.004, pull - 0.03), 0, y + 0.112, z0 + pull / 2 - 0.01)
            // (In doubles, as the web counts them: 0.3 / 0.05 is a hair under 6 there.)
            let count = Int((Double(String(pull))! / 0.05).rounded(.down))
            for i in 0..<count {
                k.add(i % 3 != 0 ? "manila" : "paper", box(0.34, 0.25, 0.006), Float(i % 2) * 0.01, y + 0.015 + Float(i % 3) * 0.008, z0 + 0.03 + Float(i) * 0.045, -0.12)
            }
        }
        k.add("cabinet", rbox(0.43, 0.285, 0.018, 0.006), 0, y, z0 + pull)
        k.add("steel", rbox(0.13, 0.016, 0.022, 0.006), 0, y - 0.04, z0 + pull + 0.02)
        k.add("brass", box(0.09, 0.045, 0.004), 0, y + 0.06, z0 + pull + 0.011); k.add("paper", box(0.078, 0.033, 0.002), 0, y + 0.06, z0 + pull + 0.0135)
    }

    private static func safeBody() -> Kit {
        let k = Kit(), w: Float = 0.62, h: Float = 0.8, d: Float = 0.6, t: Float = 0.05
        k.add("safe", rbox(t, h, d, 0.012), -w / 2 + t / 2, h / 2, 0); k.add("safe", rbox(t, h, d, 0.012), w / 2 - t / 2, h / 2, 0)
        k.add("safe", rbox(w, t, d, 0.012), 0, h - t / 2, 0); k.add("safe", rbox(w, t, d, 0.012), 0, t / 2, 0); k.add("safe", box(w, h, t), 0, h / 2, -d / 2 + t / 2)
        k.add("felt", box(w - 2 * t, 0.012, d - 2 * t), 0, h * 0.5, 0) // the shelf
        k.add("felt", box(w - 2 * t, 0.006, d - 2 * t), 0, t + 0.003, 0)
        for x in [Float(-0.24), 0.24] { for z in [Float(-0.22), 0.22] { k.add("bakelite", cyl(0.035, 0.05, 12), x, -0.02, z) } }
        return k
    }
    /// The safe's door, in a frame whose origin is the hinge (door closed lies along +x).
    private static func safeDoor() -> Kit {
        let k = Kit(), w: Float = 0.56, h: Float = 0.72
        k.add("safe", rbox(w, h, 0.06, 0.012), w / 2, h / 2, 0)
        k.add("safe", rbox(w - 0.1, h - 0.1, 0.02, 0.008), w / 2, h / 2, 0.034)
        k.add("brass", cyl(0.07, 0.03, 32), w * 0.45, h * 0.62, 0.055, HALF_PI); k.add("steel", cyl(0.05, 0.02, 32), w * 0.45, h * 0.62, 0.075, HALF_PI)
        k.add("bakelite", cyl(0.022, 0.03, 16), w * 0.45, h * 0.62, 0.09, HALF_PI)
        k.add("steel", cyl(0.014, 0.2, 10), w * 0.72, h * 0.4, 0.07, 0, 0, 0.5); k.add("steel", cyl(0.02, 0.05, 12), w * 0.72, h * 0.4, 0.05, HALF_PI)
        for y in [Float(0.14), h - 0.14] { k.add("steel", cyl(0.018, 0.12, 12), 0, y, 0.035) }
        k.add("brass", box(0.14, 0.05, 0.004), w / 2, h * 0.88, 0.046)
        return k
    }

    private static func bookcase(_ rand: NoirRand) -> Kit {
        let k = Kit(), w: Float = 1.05, h: Float = 2.05, d: Float = 0.3, t: Float = 0.025
        k.add("woodLight", box(t, h, d), -w / 2 + t / 2, h / 2, 0); k.add("woodLight", box(t, h, d), w / 2 - t / 2, h / 2, 0)
        k.add("woodLight", box(w + 0.04, 0.04, d + 0.02), 0, h, 0); k.add("woodLight", box(w, 0.1, d), 0, 0.05, 0); k.add("woodLight", box(w, h, 0.012), 0, h / 2, -d / 2 + 0.006)
        let shelves: [Float] = [0.1, 0.5, 0.88, 1.24, 1.6]
        for (s, y) in shelves.enumerated() {
            k.add("woodLight", box(w - 2 * t, 0.022, d - 0.01), 0, y + 0.011, 0)
            var x = -w / 2 + t + 0.01
            let top = (s + 1 < shelves.count ? shelves[s + 1] : h) - y - 0.05
            while x < w / 2 - t - 0.07 {
                let kind = rand()
                if kind < 0.1 { x += 0.04 + rand.f * 0.08; continue }                          // a gap
                if kind < 0.22 && s > 0 {                                                      // a box file
                    k.add("manila", rbox(0.075, min(top, 0.31), 0.24, 0.004), x + 0.04, y + 0.022 + min(top, 0.31) / 2, 0.01); k.add("paper", box(0.05, 0.07, 0.002), x + 0.04, y + 0.14, 0.131)
                    x += 0.082; continue
                }
                let bw = 0.022 + rand.f * 0.04, bh = min(top, 0.19 + rand.f * 0.11), lean: Float = rand() < 0.08 ? 0.16 : 0
                let key = rand.pick(["bookRed", "bookGreen", "bookBlue", "bookTan", "bookTan", "bookGreen"])
                let depth = 0.16 + rand.f * 0.05, bz = 0.02 + rand.f * 0.03
                k.add(key, rbox(bw, bh, depth, 0.004), x + bw / 2 + lean * bh / 2, y + 0.022 + bh / 2, bz, 0, 0, -lean)
                if rand() < 0.5 { k.add("brass", box(bw * 0.7, 0.006, 0.002), x + bw / 2, y + 0.022 + bh * 0.8, 0.125) }
                x += bw + 0.002 + lean * bh
            }
        }
        return k
    }

    private static func fedora() -> Kit {
        let k = Kit()
        k.add("hat", cyl(0.17, 0.012, 28), 0, 0.006, 0)
        k.add("hat", Geometry.cylinder(top: 0.085, bottom: 0.1, height: 0.11, radialSegments: 24).scaled(1, 1, 1.18), 0, 0.066, 0)
        k.add("bakelite", Geometry.cylinder(top: 0.102, bottom: 0.103, height: 0.028, radialSegments: 24).scaled(1, 1, 1.18), 0, 0.027, 0)
        return k
    }

    // ---------------------------------------------------------------------------------------------------------
    // The room
    // ---------------------------------------------------------------------------------------------------------

    /**
     * Everything fixed. Returns what the skin must dress or animate:
     *   prints: flat printed things; glow: parts that give light;
     *   (the blinds' slats are in the batch with everything else, and shadow everything).
     */
    static func buildRoom(_ b: Batch, _ R: Size) -> Room {
        let P = plan(R), C = P.C, win = P.win, desk = P.desk
        var out = Room(plan: P)
        let rand = NoirRand(1947)
        let T: Float = 0.25 // wall thickness: the window's reveal

        // ----- Shell -----
        b.add("floor", at(box(R.w + 0.6, 0.06, R.d + 0.6), R.w / 2, -0.03, R.d / 2 - 0.2))
        b.add("ceiling", at(box(R.w + 0.6, 0.06, R.d + 0.6), R.w / 2, R.h + 0.03, R.d / 2 - 0.2))
        // Walls run 20 cm past the floor and the ceiling, so no light gets in along a seam.
        let WH = R.h + 0.4
        b.add("wall", at(box(T, WH, R.d - C + 0.3), -T / 2, R.h / 2, (C + R.d) / 2 + 0.15))
        b.add("wall", at(box(T, WH, R.d + 0.6), R.w + T / 2, R.h / 2, R.d / 2))
        // The back wall, round the window.
        b.add("wall", at(box(win.x0 - C + 0.2, WH, T), (C + win.x0) / 2 - 0.1, R.h / 2, -T / 2))
        b.add("wall", at(box(R.w - win.x1 + 0.2, WH, T), (win.x1 + R.w) / 2 + 0.1, R.h / 2, -T / 2))
        b.add("wall", at(box(win.x1 - win.x0, win.y0 + 0.2, T), win.cx, win.y0 / 2 - 0.1, -T / 2))
        b.add("wall", at(box(win.x1 - win.x0, R.h - win.y1 + 0.2, T), win.cx, (win.y1 + R.h) / 2 + 0.1, -T / 2))
        // The angled wall, round the door.
        let Lc = C * Float(2).squareRoot(), dw: Float = 0.45, dh: Float = 2.08
        func ch(_ key: String, _ geo: MeshData, _ lx: Float, _ y: Float, _ lz: Float, _ rx: Float = 0) {
            // (The switch's toggle passes a tilt as a sixth argument on the web, where it lands on the place's
            // spread and is lost to `at`'s fixed turn: it is taken here and not used, as there.)
            b.add(key, at(geo, P.onChamfer(lx, y, lz), 0, .pi / 4, 0))
        }
        ch("wall", box(Lc / 2 - dw + 0.3, WH, 0.2), -(Lc / 2 + dw) / 2 - 0.15, R.h / 2, -0.1)
        ch("wall", box(Lc / 2 - dw + 0.3, WH, 0.2), (Lc / 2 + dw) / 2 + 0.15, R.h / 2, -0.1)
        ch("wall", box(2 * dw, R.h - dh + 0.2, 0.2), 0, (dh + R.h) / 2 + 0.1, -0.1)
        ch("wood", box(0.09, dh + 0.09, 0.03), -dw - 0.045, (dh + 0.09) / 2, 0.015); ch("wood", box(0.09, dh + 0.09, 0.03), dw + 0.045, (dh + 0.09) / 2, 0.015)
        ch("wood", box(2 * dw + 0.24, 0.11, 0.04), 0, dh + 0.055, 0.02)
        ch("wood", box(2 * dw, 0.03, 0.2), 0, 0.012, -0.1) // the threshold
        ch("bakelite", rbox(0.075, 0.115, 0.012, 0.004), -dw - 0.2, 1.3, 0.006); ch("brass", cyl(0.006, 0.03, 8), -dw - 0.2, 1.31, 0.02, HALF_PI) // the light switch

        // Skirting, dado panelling, chair rail and cornice, along every wall.
        func run(_ x0: Float, _ z0: Float, _ x1: Float, _ z1: Float) {
            let len = hypot(x1 - x0, z1 - z0), ry = atan2(-(z1 - z0), x1 - x0)
            let nx = -(z1 - z0) / len, nz = (x1 - x0) / len // the normal points to the left of the direction of travel
            func put(_ key: String, _ h: Float, _ d: Float, _ y: Float) {
                b.add(key, at(box(len, h, d), (x0 + x1) / 2 + nx * d / 2, y, (z0 + z1) / 2 + nz * d / 2, 0, ry, 0))
            }
            put("wood", 0.15, 0.022, 0.075); put("dado", 0.8, 0.008, 0.55); put("wood", 0.055, 0.03, 0.975); put("ceiling", 0.09, 0.07, R.h - 0.045)
        }
        // Directions are chosen so that "left of travel" is into the room.
        run(0, R.d, 0, C)                                              // left wall, front to back
        func xz(_ lx: Float) -> (Float, Float) { let q = P.onChamfer(lx, 0, 0); return (q.x, q.z) }
        let c0 = xz(-Lc / 2), c1 = xz(-dw - 0.09), c2 = xz(dw + 0.09), c3 = xz(Lc / 2)
        run(c0.0, c0.1, c1.0, c1.1); run(c2.0, c2.1, c3.0, c3.1)       // the angled wall, either side of the door
        run(C, 0, win.x0 - 0.09, 0); run(win.x1 + 0.09, 0, R.w, 0)     // back wall, either side of the window
        run(R.w, 0, R.w, R.d)                                          // right wall
        b.add("wood", at(box(1.98, 0.15, 0.022), win.cx, 0.075, 0.011)); b.add("dado", at(box(1.98, 0.62, 0.008), win.cx, 0.46, 0.004))

        // ----- The window -----
        let ww = win.x1 - win.x0, wh = win.y1 - win.y0, fz: Float = -0.19
        for x in [win.x0 + 0.035, win.x1 - 0.035, win.cx] { b.add("frame", at(box(x == win.cx ? 0.045 : 0.07, wh, 0.06), x, win.cy, fz)) }
        for y in [win.y0 + 0.035, win.y1 - 0.035, win.cy] { b.add("frame", at(box(ww, y == win.cy ? 0.05 : 0.07, 0.065), win.cx, y, fz)) }
        b.add("wood", at(rbox(ww + 0.2, 0.04, 0.3, 0.012), win.cx, win.y0 - 0.02, -0.07))                    // the sill board
        for x in [win.x0 - 0.05, win.x1 + 0.05] { b.add("wood", at(box(0.1, wh + 0.2, 0.03), x, win.cy, 0.015)) }
        b.add("wood", at(box(ww + 0.2, 0.12, 0.04), win.cx, win.y1 + 0.06, 0.02))
        for x in [win.cx - 0.3, win.cx + 0.3] { b.add("brass", at(rbox(0.1, 0.02, 0.03, 0.006), x, win.y0 + 0.09, fz + 0.045)) } // sash lifts
        out.glass = (V3(win.cx, win.cy, fz - 0.01), ww - 0.1, wh - 0.1)
        // The blinds: a head rail, forty slats, near enough on two tapes, a bottom rail and its cord. Three slats are bent
        // where somebody keeps parting them with two fingers to look down at the street.
        var slats: [MeshData] = []
        let pitch: Float = 0.04, tilt = 0.5, bz: Float = -0.075
        // (Counted in doubles, as on the web, so that a hair's difference cannot make it one slat more or less.)
        let n = Int(((Double(String(win.y1))! - Double(String(win.y0))! - 0.1) / 0.04).rounded(.down))
        for i in 0..<n {
            var g = segBox(ww - 0.05, 0.003, 0.05, 36, 1, 1)
            let y = win.y1 - 0.09 - Float(i) * pitch
            let bent = i >= 14 && i <= 16
            let bend: Float = bent ? (i == 15 ? 0.034 : 0.016) * (i == 14 ? -1 : 1) : (rand() < 0.12 ? 0.004 : 0)
            let whereAt: Float = bent ? -0.38 : rand.rangeF(-0.7, 0.7)
            for v in g.positions.indices {
                let p = g.positions[v]
                let u = (p.x - whereAt) / 0.1
                g.positions[v].y = p.y - bend * exp(-(u * u)) + 0.004 * cos(p.z * 60)
            }
            g.computeVertexNormals()
            let rx = Float(tilt + rand.range(-0.03, 0.03)), rz = rand.rangeF(-0.004, 0.004)
            slats.append(at(g, win.cx, y, bz, rx, 0, rz))
        }
        for s in slats { b.add("slat", s) }
        b.add("slat", at(rbox(ww - 0.03, 0.05, 0.06, 0.008), win.cx, win.y1 - 0.045, bz)); b.add("slat", at(rbox(ww - 0.05, 0.025, 0.05, 0.008), win.cx, win.y1 - 0.09 - Float(n) * pitch, bz))
        for x in [win.cx - 0.6, win.cx + 0.6] { for z in [bz - 0.027, bz + 0.027] { b.add("tape", at(box(0.03, Float(n) * pitch, 0.0015), x, win.y1 - 0.09 - Float(n) * pitch / 2, z)) } }
        b.add("tape", at(cyl(0.004, 1.1, 6), win.x1 - 0.1, win.y1 - 0.62, bz + 0.04)); b.add("wood", at(cyl(0.012, 0.06, 8, 0.006), win.x1 - 0.1, win.y1 - 1.19, bz + 0.04))
        // The radiator under it: twelve cast-iron columns, a valve and its pipe.
        for i in 0..<12 {
            let x = win.cx - 0.9 + 0.35 + Float(i) * 0.066
            b.add("iron", at(rbox(0.052, 0.6, 0.15, 0.022), x, 0.4, 0.14)); b.add("iron", at(rbox(0.06, 0.05, 0.1, 0.02), x, 0.66, 0.14)); b.add("iron", at(rbox(0.06, 0.05, 0.1, 0.02), x, 0.14, 0.14))
        }
        for x in [win.cx - 0.5, win.cx + 0.13] { b.add("iron", at(cyl(0.02, 0.1, 10), x, 0.05, 0.14)) }
        b.add("brass", at(cyl(0.022, 0.07, 12), win.cx - 0.62, 0.16, 0.14)); b.add("bakelite", at(cyl(0.032, 0.03, 12), win.cx - 0.62, 0.21, 0.14)); b.add("iron", at(cyl(0.014, 0.16, 8), win.cx - 0.62, 0.08, 0.14))

        // ----- The back wall: the pinboard, the clock -----
        let bd = P.board
        b.add("cork", at(box(BOARD_SIZE.w, BOARD_SIZE.h, 0.02), bd.x, bd.y, 0.01))
        for s in [Float(-1), 1] {
            b.add("woodLight", at(box(0.045, BOARD_SIZE.h + 0.09, 0.035), bd.x + s * (BOARD_SIZE.w / 2 + 0.022), bd.y, 0.0175))
            b.add("woodLight", at(box(BOARD_SIZE.w + 0.09, 0.045, 0.035), bd.x, bd.y + s * (BOARD_SIZE.h / 2 + 0.022), 0.0175))
        }
        out.board = (V3(bd.x, bd.y, 0.0215), BOARD_SIZE.w, BOARD_SIZE.h)
        // A brass picture light over it, on two arms.
        let ply = bd.y + BOARD_SIZE.h / 2 + 0.14
        b.add("brass", at(cyl(0.026, 0.9, 16), bd.x, ply, 0.2, 0, 0, HALF_PI))
        for s in [Float(-1), 1] { b.add("brass", at(cyl(0.008, 0.2, 8), bd.x + s * 0.3, ply, 0.1, HALF_PI)); b.add("brass", at(cyl(0.03, 0.012, 12), bd.x + s * 0.3, ply, 0.006, HALF_PI)) }
        out.glow.append(Glow(group: "bulb", geo: at(box(0.84, 0.006, 0.03), bd.x, ply - 0.024, 0.2)))
        out.boardLight = V3(bd.x, ply - 0.03, 0.21)
        b.add("bakelite", at(cyl(0.2, 0.05, 48), P.clock.x, P.clock.y, 0.025, HALF_PI)); b.add("brass", at(Geometry.torus(radius: 0.19, tube: 0.012, radialSegments: 10, tubularSegments: 48), P.clock.x, P.clock.y, 0.05))
        out.prints.append(Print(key: "clock", pos: V3(P.clock.x, P.clock.y, 0.0515), rot: .zero, w: 0.36, h: 0.36, round: true))
        out.clock = V3(P.clock.x, P.clock.y, 0.056)
        // The calendar hangs beside the door; the licence over the cabinets.
        out.calendar = (P.onChamfer(dw + 0.3, 1.52, 0.012), V3(0, .pi / 4, 0), 0.27, 0.38)
        b.add("woodLight", at(box(0.3, 0.41, 0.01), P.onChamfer(dw + 0.3, 1.52, 0.005), 0, .pi / 4, 0))
        b.add("woodLight", at(box(0.02, 0.44, 0.56), 0.01, 1.82, 2.02)); out.prints.append(Print(key: "licence", pos: V3(0.022, 1.82, 2.02), rot: V3(0, HALF_PI, 0), w: 0.5, h: 0.39))

        // ----- The left wall: two filing cabinets -----
        for z in P.cabinets { cabinet().into(b, 0.33, 0, z, 0, HALF_PI, 0) }
        // A stack of box files and a fan heater on top of them.
        for i in 0..<3 { b.add("manila", at(rbox(0.36, 0.08, 0.27, 0.006), 0.31, 1.36 + Float(i) * 0.082, P.cabinets[0] + 0.02, 0, 0.1 * Float(i - 1), 0)) }
        b.add("bakelite", at(rbox(0.24, 0.2, 0.2, 0.03), 0.3, 1.42, P.cabinets[1])); b.add("steel", at(cyl(0.085, 0.01, 24), 0.425, 1.43, P.cabinets[1], 0, 0, HALF_PI)) // an old radio set
        b.add("brass", at(cyl(0.016, 0.02, 12), 0.425, 1.36, P.cabinets[1] - 0.07, 0, 0, HALF_PI)); b.add("brass", at(cyl(0.016, 0.02, 12), 0.425, 1.36, P.cabinets[1] + 0.07, 0, 0, HALF_PI))

        // ----- The right wall: the safe (its door comes with the night), the bookcase -----
        safeBody().into(b, P.safe.x, 0.05, P.safe.z, 0, P.safe.ry, 0)
        bookcase(rand).into(b, R.w - 0.16, 0, P.bookcase.z, 0, -HALF_PI, 0)
        b.add("brass", at(ball(0.11, 24), R.w - 0.2, 2.2, P.bookcase.z - 0.25)); b.add("wood", at(cyl(0.07, 0.04, 16), R.w - 0.2, 2.09, P.bookcase.z - 0.25)) // a globe-ish trophy on top
        for i in 0..<4 { b.add(i % 2 != 0 ? "bookTan" : "bookRed", at(rbox(0.26, 0.045, 0.19, 0.005), R.w - 0.18, 2.095 + Float(i) * 0.047, P.bookcase.z + 0.22, 0, 0.2 * Float(i), 0)) }

        // ----- The desk -----
        let dk = Kit(), top = desk.top
        dk.add("wood", rbox(desk.w, 0.05, desk.d, 0.014), 0, top - 0.025, 0)
        for s in [Float(-1), 1] {
            let px = s * (desk.w / 2 - 0.26)
            dk.add("wood", rbox(0.44, top - 0.11, desk.d - 0.1, 0.01), px, (top - 0.05) / 2 + 0.03, 0)
            dk.add("wood", box(0.4, 0.06, desk.d - 0.16), px, 0.03, 0)
            dk.add("woodLight", rbox(0.34, top - 0.24, 0.012, 0.004), px, top / 2, desk.d / 2 - 0.046)                   // panels on the visitor's side
            for i in 0..<3 {
                dk.add("woodLight", rbox(0.38, 0.19, 0.014, 0.005), px, 0.2 + Float(i) * 0.205, -(desk.d / 2 - 0.045))
                dk.add("brass", rbox(0.1, 0.014, 0.02, 0.005), px, 0.2 + Float(i) * 0.205, -(desk.d / 2 - 0.03))
            }
        }
        dk.add("wood", box(desk.w - 0.9, top - 0.3, 0.02), 0, top - 0.05 - (top - 0.3) / 2, desk.d / 2 - 0.12)                                // the modesty panel
        dk.add("leather", rbox(0.72, 0.008, 0.46, 0.003), 0.08, top + 0.004, -0.12)
        dk.into(b, desk.x, 0, desk.z)
        out.panel = V3(desk.x, top - 0.05 - (top - 0.3) / 2, desk.z + desk.d / 2 - 0.108) // where a note can be knifed to the desk's front

        // The banker's lamp: a brass foot and stem, and a green glass shade over the bulb.
        let lx = P.lamp.x, lz = P.lamp.z
        b.add("brass", at(rbox(0.2, 0.025, 0.13, 0.01), lx, top + 0.0125, lz)); b.add("brass", at(cyl(0.012, 0.3, 12), lx, top + 0.17, lz - 0.03))
        b.add("brass", at(cyl(0.01, 0.1, 10), lx, top + 0.325, lz - 0.0, HALF_PI * 0.5)); b.add("brass", at(cyl(0.012, 0.34, 10), lx, top + 0.36, lz + 0.03, 0, 0, HALF_PI))
        let shade = Geometry.cylinder(top: 0.075, bottom: 0.075, height: 0.32, radialSegments: 28, heightSegments: 1, openEnded: false, thetaStart: 0, thetaLength: .pi).rotatedZ(HALF_PI)
        out.glow.append(Glow(group: "shade", geo: at(shade, lx, top + 0.345, lz + 0.03)))
        out.glow.append(Glow(group: "bulb", geo: at(cyl(0.02, 0.2, 10), lx, top + 0.345, lz + 0.03, 0, 0, HALF_PI)))
        b.add("brass", at(cyl(0.0025, 0.1, 5), lx + 0.1, top + 0.29, lz + 0.05)); b.add("brass", at(ball(0.008, 8), lx + 0.1, top + 0.235, lz + 0.05))
        out.lampLight = V3(lx, top + 0.33, lz + 0.03)

        // The typewriter, its back to you: a black body, the platen and its knobs, a sheet in it, the key bank beyond.
        let tw = Kit()
        tw.add("bakelite", rbox(0.37, 0.1, 0.32, 0.02), 0, 0.05, 0); tw.add("bakelite", rbox(0.37, 0.07, 0.12, 0.02), 0, 0.13, 0.09)
        tw.add("bakelite", cyl(0.026, 0.44, 16), 0, 0.2, 0.09, 0, 0, HALF_PI); for s in [Float(-1), 1] { tw.add("steel", cyl(0.03, 0.025, 16), s * 0.235, 0.2, 0.09, 0, 0, HALF_PI) }
        tw.add("paper", box(0.215, 0.24, 0.001), 0.01, 0.33, 0.105, 0.12); tw.add("steel", rbox(0.3, 0.012, 0.012, 0.004), 0, 0.235, 0.06)
        tw.add("steel", cyl(0.006, 0.16, 6), -0.24, 0.26, 0.05, 0.5, 0, 0.4)
        for r in 0..<4 { for c in 0..<11 { tw.add("steel", cyl(0.0095, 0.012, 10), (Float(c) - 5 + Float(r % 2) * 0.5) * 0.027, 0.105 - Float(r) * 0.014, -0.06 - Float(r) * 0.028) } }
        tw.add("brass", box(0.12, 0.022, 0.002), 0, 0.07, 0.161)
        tw.into(b, desk.x + 0.14, top, desk.z - 0.1)

        // The telephone (its handset is the skin's, so that it can jump when it rings).
        let px = P.phone.x, pz = P.phone.z, ph = Kit()
        ph.add("bakelite", Geometry.cylinder(top: 0.075, bottom: 0.105, height: 0.085, radialSegments: 28).scaled(1, 1, 0.85), 0, 0.0425, 0)
        ph.add("bakelite", rbox(0.19, 0.03, 0.05, 0.012), 0, 0.1, -0.02); for s in [Float(-1), 1] { ph.add("bakelite", rbox(0.022, 0.05, 0.07, 0.008), s * 0.085, 0.125, -0.02) }
        ph.add("steel", cyl(0.058, 0.008, 32), 0, 0.06, 0.07, 1.0); ph.add("paper", cyl(0.024, 0.009, 16), 0, 0.061, 0.071, 1.0)
        ph.into(b, px, top, pz, 0, -0.35, 0)
        let cord = Curve3([V3(px - 0.08, top + 0.02, pz - 0.05), V3(px - 0.2, top + 0.006, pz - 0.2), V3(px - 0.1, top + 0.006, pz - 0.36), V3(px + 0.05, top - 0.05, pz - 0.5)])
        b.add("bakelite", Geometry.tube(cord, tubularSegments: 24, radius: 0.005, radialSegments: 6))
        out.handset = V4(px, top + 0.16, pz - 0.02, -0.35)

        // The brass nameplate on the desk's front edge, and the ashtray.
        b.add("brass", at(rbox(0.3, 0.06, 0.035, 0.006), desk.x + 0.52, top + 0.03, desk.z + desk.d / 2 - 0.06, -0.3))
        out.prints.append(Print(key: "nameplate", pos: V3(desk.x + 0.52, top + 0.033, desk.z + desk.d / 2 - 0.0405), rot: V3(-0.3, 0, 0), w: 0.27, h: 0.05, metal: true))
        out.ashtray = V3(desk.x - 0.2, top, desk.z - 0.2)
        b.add("glass", at(cyl(0.065, 0.022, 24, 0.075), out.ashtray).translated(V3(0, 0.011, 0))); b.add("void", at(cyl(0.055, 0.004, 24), out.ashtray.x, top + 0.021, out.ashtray.z))

        // The swivel chair, left as it stopped turning; the rug; the waste bin; the umbrella stand; the ceiling fan's mount.
        swivelChair().into(b, desk.x + 0.1, 0, desk.z - 0.95, 0, 2.5, 0)
        b.add("carpet", at(box(3.0, 0.014, 2.1), desk.x - 0.1, 0.007, desk.z + 0.25)); for s in [Float(-1), 1] { b.add("carpetEdge", at(box(3.0, 0.016, 0.09), desk.x - 0.1, 0.008, desk.z + 0.25 + s * 1.0)) }
        b.add("bin", at(Geometry.cylinder(top: 0.15, bottom: 0.115, height: 0.32, radialSegments: 20, heightSegments: 1, openEnded: true), desk.x + 1.05, 0.16, desk.z + 0.35)); b.add("bin", at(cyl(0.115, 0.01, 20), desk.x + 1.05, 0.005, desk.z + 0.35))
        for i in 0..<5 {
            let r = 0.04 + rand.f * 0.02, x = desk.x + 1.05 + rand.rangeF(-0.06, 0.06), z = desk.z + 0.35 + rand.rangeF(-0.06, 0.06), rx = rand.f * 3, ry = rand.f * 3
            b.add("paper", at(Geometry.icosahedronFlat(radius: r, detail: 0), x, 0.1 + Float(i) * 0.045, z, rx, ry, 0))
        }
        b.add("paper", at(Geometry.icosahedronFlat(radius: 0.045, detail: 0), desk.x + 1.3, 0.04, desk.z + 0.5, 1, 2, 0))
        let us = P.onChamfer(dw + 0.33, 0, 0.2)
        b.add("bin", at(Geometry.cylinder(top: 0.11, bottom: 0.1, height: 0.5, radialSegments: 20, heightSegments: 1, openEnded: true), us.x, 0.25, us.z)); b.add("brass", at(cyl(0.1, 0.012, 20), us.x, 0.006, us.z))
        b.add("bakelite", at(cyl(0.012, 0.85, 8, 0.03), us.x + 0.02, 0.45, us.z, 0.08, 0, 0.06))
        b.add("wood", at(Geometry.torus(radius: 0.04, tube: 0.011, radialSegments: 8, tubularSegments: 14, arc: .pi), us.x + 0.045, 0.9, us.z - 0.03, 0, 0, 0.06))
        b.add("brass", at(cyl(0.012, 0.3, 10), P.fan.x, R.h - 0.15, P.fan.z)); b.add("brass", at(cyl(0.07, 0.06, 20, 0.04), P.fan.x, R.h - 0.03, P.fan.z))
        // The coat stand.
        b.add("wood", at(cyl(0.2, 0.035, 24, 0.17), P.stand.x, 0.0175, P.stand.z)); b.add("wood", at(cyl(0.024, 1.78, 12, 0.02), P.stand.x, 0.92, P.stand.z)); b.add("wood", at(ball(0.035, 12), P.stand.x, 1.83, P.stand.z))
        // Its arms: four long ones round the top, each rising outward from the pole and ending in a knob, and four
        // short pegs lower down, set between them. Each is leaned outward first and only then turned round the pole.
        func arm(_ a: Float, _ y0: Float, _ len: Float, _ lean: Float) {
            let g = cyl(0.011, len, 8, 0.009).rotatedZ(-lean).translated(V3(0.02 + sin(lean) * len / 2, y0 + cos(lean) * len / 2, 0))
            let knob = ball(0.017, 10).translated(V3(0.02 + sin(lean) * len, y0 + cos(lean) * len, 0))
            for part in [g, knob] { b.add("wood", part.rotatedY(a).translated(V3(P.stand.x, 0, P.stand.z))) }
        }
        for i in 0..<4 { arm(P.hookAngle(i), 1.62, 0.22, 0.9); arm(P.hookAngle(i) + .pi / 4, 1.38, 0.11, 1.1) }
        b.add("wood", at(cyl(0.032, 0.03, 12), P.stand.x, 1.62, P.stand.z)); b.add("wood", at(cyl(0.03, 0.025, 12), P.stand.x, 1.38, P.stand.z))
        // A mouse hole in the skirting, at the foot of the back wall near the bookcase.
        out.hole = V3(R.w - 0.75, 0, 0.024)
        b.add("void", at(Geometry.circle(radius: 0.045, segments: 16, thetaStart: 0, thetaLength: .pi), out.hole.x, 0, 0.0228))
        return out
    }

    /// The door's leaf, in its own frame: the hinge edge at x = 0, the face that looks into the office toward +z.
    static func buildDoor(_ b: Batch) -> (pos: V3, w: Float, h: Float) {
        let w: Float = 0.88, h: Float = 2.06, gx = w / 2, gy = PANE.y + PANE.h / 2
        b.add("wood", at(rbox(w, PANE.y - 0.02, 0.045, 0.006), w / 2, (PANE.y - 0.02) / 2 + 0.01, 0))
        b.add("woodLight", at(rbox(w - 0.24, PANE.y - 0.3, 0.012, 0.004), w / 2, PANE.y / 2, 0.024))
        for x in [(w - PANE.w) / 4, w - (w - PANE.w) / 4] { b.add("wood", at(rbox((w - PANE.w) / 2, h, 0.045, 0.006), x, h / 2, 0)) }
        b.add("wood", at(rbox(w, h - PANE.y - PANE.h, 0.045, 0.006), w / 2, (h + PANE.y + PANE.h) / 2, 0))
        for s in [Float(-1), 1] {
            b.add("wood", at(box(0.014, PANE.h, 0.012), gx + s * (PANE.w / 2 - 0.005), gy, 0.02)); b.add("wood", at(box(PANE.w, 0.014, 0.012), gx, gy + s * (PANE.h / 2 - 0.005), 0.02))
        }
        b.add("brass", at(rbox(0.06, 0.2, 0.008, 0.003), w - 0.07, 1.0 - 0.08, 0.027)); b.add("brass", at(cyl(0.012, 0.05, 10), w - 0.07, 0.95, 0.05, HALF_PI))
        b.add("brass", at(ball(0.032, 16).scaled(1, 1, 0.8), w - 0.07, 0.95, 0.085))
        for y in [Float(0.25), 1.05, 1.85] { b.add("brass", at(cyl(0.009, 0.1, 8), 0.0, y, 0.027)) }
        return (V3(gx, gy, 0.006), PANE.w - 0.012, PANE.h - 0.012)
    }

    // ---------------------------------------------------------------------------------------------------------
    // What a night adds
    // ---------------------------------------------------------------------------------------------------------

    /// The room's state on night `n` (0 Monday .. 3 Thursday), into batch `b`.
    static func buildNight(_ b: Batch, _ R: Size, _ n: Int) -> Night {
        let P = plan(R), desk = P.desk, top = desk.top
        var out = Night()
        let rand = NoirRand(100 + n)

        // Filing cabinets: shut, except on Wednesday.
        let pulls: [[Float]] = n == 2 ? [[0.42, 0, 0.3, 0.18], [0, 0.36, 0, 0.44]] : [[0, 0, 0, 0], [0, 0, n == 1 ? 0.12 : 0, 0]]
        for (i, z) in P.cabinets.enumerated() {
            let k = Kit()
            for (row, p) in pulls[i].enumerated() { drawer(k, row, p) }
            k.into(b, 0.33, 0, z, 0, HALF_PI, 0)
        }

        // The safe: shut until Thursday, when it stands open with the sapphire on its shelf.
        safeDoor().into(b, P.onSafe(-0.28, 0.04, 0.33), 0, P.safe.ry + (n == 3 ? -1.9 : 0), 0)
        if n == 3 {
            out.gem = P.onSafe(0, 0.4 + 0.075, 0.08)
            b.add("felt", at(rbox(0.16, 0.03, 0.16, 0.01), P.onSafe(0, 0.4 + 0.02, 0.08), 0, P.safe.ry, 0))
            for i in 0..<4 {
                b.add("money", at(rbox(0.16, 0.035, 0.075, 0.004), P.onSafe(-0.08 + Float(i % 2) * 0.18, 0.075 + Float(i / 2) * 0.036, 0.1), 0, P.safe.ry + 0.1 * Float(i), 0))
            }
        }

        // The visitor's chair: by the desk, and on Wednesday on its side.
        if n == 2 { woodenChair().into(b, desk.x - 1.25, 0.23, desk.z + 0.75, 0, 0.7, HALF_PI * 0.98) }
        else { woodenChair().into(b, desk.x - 0.75, 0, desk.z + 1.0, 0, .pi - 0.5, 0) }

        // The coat stand: Quill's coat and hat are on it when Quill has been in.
        if n == 1 || n == 3 {
            let prof: [V2] = [V2(0.02, 0), V2(0.25, 0.02), V2(0.24, 0.45), V2(0.195, 0.78), V2(0.2, 0.95), V2(0.225, 1.08), V2(0.13, 1.17), V2(0.05, 1.22), V2(0.0, 1.22)] // hem, waist, shoulders, collar
            // The coat hangs by its collar from one arm's knob, flat side to the pole; the hat sits on the arm opposite.
            let h = P.hook(0), turn = P.hookAngle(0) + HALF_PI
            b.add("coat", at(Geometry.lathe(prof, segments: 20).scaled(1, 1, 0.5), h.x, h.y - 1.2, h.z, 0, turn, 0))
            let belt = Geometry.torus(radius: 0.197, tube: 0.014, radialSegments: 6, tubularSegments: 28).rotatedX(HALF_PI).scaled(1, 1.6, 0.5)
            b.add("coatBelt", at(belt, h.x, h.y - 1.2 + 0.78, h.z, 0, turn, 0)) // the belt
            if n == 1 {
                let t = P.hook(2), a = P.hookAngle(2)
                fedora().into(b, t.x - cos(a) * 0.03, t.y - 0.035, t.z + sin(a) * 0.03, 0.35 * sin(a), 0, -0.35 * cos(a))
            }
        }
        if n == 3 { fedora().into(b, desk.x - 0.1, top, desk.z + 0.18, 0, 0.4, 0) }

        // On the desk.
        func paperAt(_ x: Float, _ z: Float, _ ry: Float, _ key: String = "paper") {
            b.add(key, at(box(0.21, 0.002, 0.297), desk.x + x, top + 0.002 + rand.f * 0.004, desk.z + z, 0, ry, 0))
        }
        func folder(_ x: Float, _ z: Float, _ ry: Float, _ i: Int = 0) {
            b.add("manila", at(rbox(0.33, 0.008, 0.24, 0.003), desk.x + x, top + 0.006 + Float(i) * 0.009, desk.z + z, 0, ry, 0))
        }
        folder(-0.3, 0.2, 0.3); folder(-0.31, 0.19, 0.15, 1)
        if n >= 1 {
            // The front page, folded and stood against the typewriter.
            let nz = desk.z + 0.17, nx = desk.x + 0.2
            b.add("paper", at(rbox(0.41, 0.32, 0.012, 0.004), nx, top + 0.15, nz, -0.42))
            out.prints.append(Print(key: n == 3 ? "paperB" : "paperA", pos: V3(nx, top + 0.15 + 0.003, nz + 0.0075), rot: V3(-0.42, 0, 0), w: 0.4, h: 0.31))
            // A cup and saucer; the cigarette, still going.
            b.add("china", at(cyl(0.07, 0.01, 20), desk.x + 0.45, top + 0.005, desk.z - 0.25)); b.add("china", at(cyl(0.036, 0.06, 18, 0.042), desk.x + 0.45, top + 0.04, desk.z - 0.25))
            b.add("void", at(cyl(0.037, 0.003, 18), desk.x + 0.45, top + 0.069, desk.z - 0.25))
            b.add("paper", at(cyl(0.0045, 0.075, 8), P.desk.x - 0.2 + 0.03, top + 0.027, desk.z - 0.2 + 0.02, 0, 0.6, 1.35))
            out.glow.append(Glow(group: "ember", geo: at(cyl(0.0048, 0.008, 8), P.desk.x - 0.2 + 0.001, top + 0.034, desk.z - 0.2 + 0.04, 0, 0.6, 1.35)))
            out.smoke = V3(P.desk.x - 0.2, top + 0.04, desk.z - 0.16)
            paperAt(0.0, -0.2, 0.2); paperAt(0.02, -0.19, -0.1)
        } else {
            paperAt(0.05, -0.15, 0.1)
        }
        if n >= 2 {
            // The bottle and a glass (two on Thursday).
            let bx = desk.x + 0.72, bzz = desk.z - 0.22
            let prof: [V2] = [V2(0, 0), V2(0.04, 0), V2(0.04, 0.17), V2(0.03, 0.2), V2(0.013, 0.23), V2(0.013, 0.29), V2(0.016, 0.29), V2(0.016, 0.3), V2(0, 0.3)]
            b.add("amber", at(Geometry.lathe(prof, segments: 20), bx, top, bzz))
            b.add("paper", at(Geometry.cylinder(top: 0.0405, bottom: 0.0405, height: 0.08, radialSegments: 20, heightSegments: 1, openEnded: true), bx, top + 0.09, bzz))
            for i in 0..<(n == 3 ? 2 : 1) {
                let gx = bx - 0.15 - Float(i) * 0.12, gz = bzz + 0.12 + Float(i) * 0.03
                b.add("glass", at(Geometry.cylinder(top: 0.036, bottom: 0.03, height: 0.085, radialSegments: 18, heightSegments: 1, openEnded: true), gx, top + 0.0425, gz))
                b.add("amber", at(cyl(0.028, 0.025, 18, 0.032), gx, top + 0.0145, gz))
            }
        }
        if n == 2 {
            // Turned over: paper across the floor, a drawer's worth of folders, and the note, knifed to the front of the desk.
            for i in 0..<26 {
                let sheet = i % 4 != 0
                let x = rand.rangeF(0.7, Double(desk.x) - 0.9), z = rand.rangeF(1.3, 3.5), ry = rand.f * 6.3
                b.add(sheet ? "paper" : "manila", at(box(sheet ? 0.21 : 0.33, 0.002, sheet ? 0.297 : 0.24), x, 0.004 + Float(i) * 0.0012, z, 0, ry, 0))
            }
            for i in 0..<7 {
                let x = desk.x + rand.rangeF(-0.6, 0.5), z = desk.z + rand.rangeF(0.5, 1.2), ry = rand.f * 6.3
                b.add("paper", at(box(0.21, 0.002, 0.297), x, 0.018 + Float(i) * 0.001, z, 0, ry, 0))
            }
            let nx = desk.x - 0.05, ny = top - 0.3, nz = desk.z + desk.d / 2 - 0.108
            b.add("paper", at(box(0.3, 0.19, 0.002), nx, ny, nz + 0.002, 0, 0, 0.06))
            out.prints.append(Print(key: "dropit", pos: V3(nx, ny, nz + 0.0035), rot: V3(0, 0, 0.06), w: 0.3, h: 0.19))
            b.add("steel", at(box(0.022, 0.003, 0.12), nx + 0.02, ny + 0.078, nz + 0.06, 0.25, 0, 0.3)); b.add("wood", at(rbox(0.03, 0.022, 0.11, 0.008), nx + 0.02, ny + 0.106, nz + 0.17, 0.25, 0, 0.3))
            b.add("glass", at(Geometry.icosahedronFlat(radius: 0.03, detail: 0), 1.1, 0.02, 1.25))
            for _ in 0..<9 { // glass from the door
                let r = 0.012 + rand.f * 0.02, x = 0.9 + rand.f * 0.7, z = 1.0 + rand.f * 0.6, rx = rand.f * 3, ry = rand.f * 3
                b.add("glass", at(Geometry.tetrahedron(radius: r), x, 0.008, z, rx, ry, 0))
            }
        }
        if n == 3 {
            let fx = desk.x - 0.42, fz = desk.z + 0.25
            b.add("manila", at(rbox(0.33, 0.25, 0.008, 0.003), fx, top + 0.118, fz, -0.5, 0.15, 0))
            out.prints.append(Print(key: "closed", pos: V3(fx + 0.0007, top + 0.118 + 0.002, fz + 0.005), rot: V3(-0.5, 0.15, 0), w: 0.32, h: 0.24))
        }
        if n == 0 { out.envelope = (P.onChamfer(0.05, 0.006, -0.12), P.onChamfer(0.1, 0.006, 0.42), .pi / 4 + 0.2) }
        else if n == 1 {
            b.add("paper", at(box(0.24, 0.003, 0.12), desk.x - 0.62, top + 0.003, desk.z + 0.26, 0, 0.5, 0)); b.add("paper", at(box(0.11, 0.002, 0.15), desk.x - 0.55, top + 0.007, desk.z + 0.2, 0, -0.3, 0))
        }
        return out
    }
}
