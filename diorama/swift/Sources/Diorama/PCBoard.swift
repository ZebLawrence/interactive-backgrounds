import Foundation
import simd

// Diorama — the motherboard's printed circuit board, painted once at load, and the printed labels (pcboard.js).
//
// The rule (Trawler's): what is PRINTED is a texture, because printing is flat; what catches the light is
// geometry. A circuit board is the limiting case of printing: solder mask over etched copper, 35 microns of
// relief, with white silkscreen on top. So the board is three maps painted in millimetres at ten pixels to
// the millimetre (0.1 mm a pixel, which is finer than a 4K screen can show at arm's length):
//
//   colour      matte black solder mask, the faintly lighter copper under it, tinned pads and vias, silkscreen
//   normal      from a height map painted alongside: traces stand 35 microns proud, pads and passives more,
//               so a light raking across the board picks every trace out
//   roughness   mask is satin, copper under mask a little glossier, tin bright, silkscreen chalky
//   + metalness (same image, blue channel): only the bare tin
//
// Everything is decided from one seeded random stream, so a board is the same every time for a seed.

struct PCBox { let x: Float, y: Float, w: Float, h: Float }

/// The board: full-size ATX, 305 x 244 mm, origin at its bottom-left as seen through the side panel.
enum PCBoard {
    static let w: Float = 0.305, h: Float = 0.244, thick: Float = 0.0016, standoff: Float = 0.0065
    static let cpu = (x: Float(0.105), y: Float(0.172), size: Float(0.046))
    static let ramX: [Float] = [0.168, 0.1776, 0.1872, 0.1968], ramY: [Float] = [0.098, 0.2395]
    static let atx24 = PCBox(x: 0.294, y: 0.1775, w: 0.0105, h: 0.052)
    static let eps = PCBox(x: 0.047, y: 0.2375, w: 0.021, h: 0.0105)
    static let pcieY: [Float] = [0.0885, 0.0682, 0.0479, 0.0276], pcieX: [Float] = [0.0345, 0.124]
    static let m2 = [PCBox(x: 0.17, y: 0.0725, w: 0.092, h: 0.024), PCBox(x: 0.17, y: 0.031, w: 0.092, h: 0.024)]
    static let chipset = PCBox(x: 0.256, y: 0.066, w: 0.058, h: 0.062)
    static let vrmLeft = PCBox(x: 0.0445, y: 0.168, w: 0.026, h: 0.108)
    static let vrmTop = PCBox(x: 0.107, y: 0.2265, w: 0.094, h: 0.021)
    static let io = PCBox(x: 0.0165, y: 0.172, w: 0.033, h: 0.144)
    static let sata = PCBox(x: 0.2985, y: 0.07, w: 0.013, h: 0.056)
    static let battery = (x: Float(0.232), y: Float(0.112), r: Float(0.01))
    static let holes: [(Float, Float)] = [(0.0064, 0.2377), (0.1397, 0.2377), (0.2985, 0.2377), (0.0064, 0.0825), (0.1397, 0.0825),
                                          (0.2985, 0.0825), (0.0064, 0.0064), (0.1397, 0.0064), (0.2985, 0.0064)]
}

private let PX = 10.0 // pixels per millimetre
private let MM_PER_LEVEL = 0.6 / 255 // the height map's scale: 255 levels are 0.6 mm

/// A small seeded generator (mulberry32).
private final class PCRand {
    private let g: Seeded
    init(_ seed: Int) { g = Seeded(seed) }
    func callAsFunction() -> Double { g.next() }
    func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * g.next() }
    func int(_ lo: Int, _ hi: Int) -> Int { Int(floor(range(Double(lo), Double(hi + 1)))) }
    func pick<T>(_ arr: [T]) -> T { arr[Int(floor(g.next() * Double(arr.count)))] }
}

private typealias P2 = (Double, Double)

private func norm(_ dx: Double, _ dy: Double) -> P2 {
    var l = hypot(dx, dy)
    if l == 0 { l = 1 }
    return (-dy / l, dx / l)
}

/// The polyline `pts` moved sideways by `d`, with mitred corners, so parallel traces stay parallel round bends.
private func offsetPath(_ pts: [P2], _ d: Double) -> [P2] {
    var out: [P2] = []
    for i in pts.indices {
        let a = pts[max(0, i - 1)], b = pts[i], c = pts[min(pts.count - 1, i + 1)]
        let n1 = norm(b.0 - a.0, b.1 - a.1), n2 = norm(c.0 - b.0, c.1 - b.1)
        let u = i == 0 ? n2 : n1, v = i == pts.count - 1 ? n1 : n2
        let k = d / max(0.35, 1 + u.0 * v.0 + u.1 * v.1)
        out.append((b.0 + (u.0 + v.0) * k, b.1 + (u.1 + v.1) * k))
    }
    return out
}

/// JavaScript's Math.round (halves go up).
private func jsRound(_ x: Double) -> Int { Int(floor(x + 0.5)) }

extension PCBoard {
    /// Painted once for the app: a rebuilt scene reuses them.
    private static var cached: (map: Tex, normalMap: Tex, roughnessMap: Tex)?

    static func maps(seed: Int) -> (map: Tex, normalMap: Tex, roughnessMap: Tex) {
        if let c = cached { return c }
        let m = paint(seed: seed)
        cached = m
        return m
    }

    /// Paints the board. Returns (map, normalMap, roughnessMap) (the last doubles as the metalness map), sized
    /// for the board and laid so that u runs along its width and v up its height.
    static func paint(seed: Int = 1) -> (map: Tex, normalMap: Tex, roughnessMap: Tex) {
        let rand = PCRand(seed)
        let BW = Double(PCBoard.w) * 1000, BH = Double(PCBoard.h) * 1000
        let W = jsRound(BW * PX), H = jsRound(BH * PX)
        let col = Canvas(W, H), hgt = Canvas(W, H), rm = Canvas(W, H)
        let C = col.context2D, Hc = hgt.context2D, R = rm.context2D
        // Work in millimetres with y up, as the board is described.
        for g in [C, Hc, R] { g.setTransform(PX, 0, 0, -PX, 0, Double(H)); g.lineJoin = .miter; g.lineCap = .butt }
        func grey(_ v: Int) -> Paint { .css("rgb(\(v),\(v),\(v))") }
        func rmc(_ rough: Double, _ metal: Double = 0) -> Paint { .css("rgb(0,\(jsRound(rough * 255)),\(jsRound(metal * 255)))") }

        // --- Solder mask: matte black with a breath of blue; a satin 0.5 roughness ---
        C.fillStyle = "#0c0e11"; C.fillRect(0, 0, BW, BH)
        Hc.fillStyle = grey(96); Hc.fillRect(0, 0, BW, BH)
        R.fillStyle = rmc(0.5); R.fillRect(0, 0, BW, BH)

        // Copper pours: big flat areas of copper under the mask, a shade lighter and a hair proud.
        func pour(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
            C.fillStyle = "#10141a"; C.fillRect(x, y, w, h)
            Hc.fillStyle = grey(102); Hc.fillRect(x, y, w, h)
            R.fillStyle = rmc(0.44); R.fillRect(x, y, w, h)
        }
        for _ in 0..<26 { pour(rand.range(4, BW - 60), rand.range(4, BH - 40), rand.range(14, 70), rand.range(8, 44)) }

        // --- Traces ---
        // A bundle is a route of 45-degree segments carrying k parallel traces. Under the mask copper is only a
        // shade lighter than the board; what shows it is its relief and its slightly glossier mask.
        var vias: [P2] = []
        func via(_ x: Double, _ y: Double) { vias.append((x, y)) }
        func bundle(_ pts: [P2], _ k: Int, _ pitch: Double = 0.36, _ width: Double = 0.16) {
            for i in 0..<k {
                let p = offsetPath(pts, (Double(i) - Double(k - 1) / 2) * pitch)
                for (g, style) in [(C, Paint.css("#161b22")), (Hc, grey(112)), (R, rmc(0.4))] {
                    g.strokeStyle = style; g.lineWidth = width
                    g.beginPath()
                    for (j, q) in p.enumerated() { if j > 0 { g.lineTo(q.0, q.1) } else { g.moveTo(q.0, q.1) } }
                    g.stroke()
                }
                if rand() < 0.5 { via(p[p.count - 1].0, p[p.count - 1].1) }
                if rand() < 0.3 { via(p[0].0, p[0].1) }
            }
        }
        let DIRS: [P2] = [(1, 0), (1, 1), (0, 1), (-1, 1), (-1, 0), (-1, -1), (0, -1), (1, -1)].map { (x: Double, y: Double) -> P2 in
            let l = hypot(x, y)
            return (x / l, y / l)
        }
        /// A route that wanders from (x, y) roughly toward heading `d` (0..7), turning 45 degrees at a time.
        func route(_ x0: Double, _ y0: Double, _ d0: Int, _ steps: Int, _ lenLo: Double, _ lenHi: Double) -> [P2] {
            var x = x0, y = y0, d = d0
            var pts: [P2] = [(x, y)]
            for _ in 0..<steps {
                let len = rand.range(lenLo, lenHi)
                x = min(BW - 3, max(3, x + DIRS[d].0 * len)); y = min(BH - 3, max(3, y + DIRS[d].1 * len))
                pts.append((x, y))
                d = (d + rand.pick([-1, 1, 0, 1, -1]) + 8) % 8
            }
            return pts
        }

        let cx = Double(PCBoard.cpu.x) * 1000, cy = Double(PCBoard.cpu.y) * 1000
        let ramX = PCBoard.ramX.map { Double($0) * 1000 }
        // The memory bus: wide, length-matched bundles from the socket's right side to the four DIMM slots.
        for i in 0..<9 {
            let f = Double(i), y0 = cy - 20 + f * 5
            bundle([(cx + 24, y0), (cx + 32 + f * 1.2, y0), (cx + 40 + f * 1.2, y0 + (f - 4) * 3.2), (ramX[0] - 4, y0 + (f - 4) * 3.2)], 10, 0.3, 0.13)
        }
        // Serpentine length matching between the slots.
        for s in 0..<3 {
            for j in 0..<14 {
                let x0 = ramX[s] + 3.2, y0 = 104 + Double(j) * 9.6
                var pts: [P2] = []
                for m in 0...8 { pts.append((x0 + Double(m % 2) * 3.0, y0 + Double(m) * 0.9)) }
                bundle(pts, 1, 0.3, 0.13)
            }
        }
        // PCIe lanes: from under the socket down to the slots, as paired differential traces.
        let pcie0 = Double(PCBoard.pcieY[0]) * 1000
        for i in 0..<16 {
            let f = Double(i), x0 = cx - 18 + f * 2.4
            bundle([(x0, cy - 26), (x0, cy - 40 - f * 0.6), (x0 - 14 + f * 0.4, cy - 54 - f * 0.2), (x0 - 14 + f * 0.4, pcie0 + 6)], 2, 0.34, 0.14)
        }
        // Power: fat traces from the VRMs to the socket.
        for i in 0..<10 { let y = cy - 34 + Double(i) * 7.4; bundle([(58, y), (cx - 26, y)], 1, 1, 2.4) }
        for i in 0..<9 { let x = cx - 34 + Double(i) * 8.2; bundle([(x, 216), (x, cy + 26)], 1, 1, 2.4) }
        // Chipset fan-out and everything else: wandering bundles.
        let chx = Double(PCBoard.chipset.x) * 1000, chy = Double(PCBoard.chipset.y) * 1000
        for _ in 0..<46 {
            let r = route(chx + rand.range(-30, 30), chy + rand.range(-30, 30), rand.int(0, 7), rand.int(2, 5), 6, 30)
            bundle(r, rand.int(2, 9))
        }
        for _ in 0..<150 {
            let r = route(rand.range(6, BW - 6), rand.range(6, BH - 6), rand.int(0, 7), rand.int(2, 6), 4, 34)
            bundle(r, rand.int(1, 7))
        }

        // --- Vias: a tinned ring round a drilled hole ---
        for _ in 0..<1400 { via(rand.range(3, BW - 3), rand.range(3, BH - 3)) }
        for (x, y) in vias {
            let r = 0.32
            C.fillStyle = "#7d858c"; C.beginPath(); C.arc(x, y, r, 0, 7); C.fill()
            C.fillStyle = "#050607"; C.beginPath(); C.arc(x, y, r * 0.45, 0, 7); C.fill()
            Hc.fillStyle = grey(116); Hc.beginPath(); Hc.arc(x, y, r, 0, 7); Hc.fill()
            Hc.fillStyle = grey(70); Hc.beginPath(); Hc.arc(x, y, r * 0.45, 0, 7); Hc.fill()
            R.fillStyle = rmc(0.3, 1); R.beginPath(); R.arc(x, y, r, 0, 7); R.fill()
        }

        // --- Surface-mount parts too small to model: painted, with their height ---
        func tin(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ lift: Int = 150) {
            C.fillStyle = "#9aa1a7"; C.fillRect(x, y, w, h)
            Hc.fillStyle = grey(lift); Hc.fillRect(x, y, w, h)
            R.fillStyle = rmc(0.28, 1); R.fillRect(x, y, w, h)
        }
        func body(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ colour: String, _ lift: Int = 200, _ rough: Double = 0.6) {
            C.fillStyle = .css(colour); C.fillRect(x, y, w, h)
            Hc.fillStyle = grey(lift); Hc.fillRect(x, y, w, h)
            R.fillStyle = rmc(rough); R.fillRect(x, y, w, h)
        }
        /// A chip resistor or capacitor (0402 to 0805), lying along x or y.
        func passive(_ x: Double, _ y: Double, _ len: Double, _ wid: Double, _ vertical: Bool, _ colour: String) {
            let w = vertical ? wid : len, h = vertical ? len : wid
            tin(x - w / 2, y - h / 2, w, h, 190)
            if vertical { body(x - w / 2, y - h * 0.26, w, h * 0.52, colour, 215) }
            else { body(x - w * 0.26, y - h / 2, w * 0.52, h, colour, 215) }
        }
        func passiveRow(_ x: Double, _ y: Double, _ n: Int, _ vertical: Bool, _ step: Double = 1.5) {
            let big = rand() < 0.3, len = big ? 2.0 : 1.0, wid = big ? 1.25 : 0.5
            let colour = rand() < 0.55 ? "#b08a5a" : "#17181a" // ceramic capacitors are tan, resistors black
            for i in 0..<n { passive(x + (vertical ? Double(i) * step : 0), y + (vertical ? 0 : Double(i) * step), len, wid, vertical, colour) }
        }
        for _ in 0..<230 {
            let x = rand.range(6, BW - 12), y = rand.range(6, BH - 12)
            let n = rand.int(1, 8)
            let vertical = rand() < 0.5
            passiveRow(x, y, n, vertical, rand.range(1.2, 2.2))
        }
        // Decoupling capacitors crowd the back of the socket and the DIMM slots.
        for _ in 0..<60 {
            let x = cx + rand.range(-34, 34), y = cy + rand.range(-34, 34)
            let n = rand.int(2, 6)
            passiveRow(x, y, n, rand() < 0.5, 1.4)
        }
        /// A small IC (SOIC / QFN): a black body, legs on two or four sides, laser marking.
        func chip(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ quad: Bool) {
            let n = max(3, jsRound(w / 0.65))
            for i in 0..<n {
                let px = x - w / 2 + (Double(i) + 0.5) * w / Double(n)
                tin(px - 0.15, y - h / 2 - 0.55, 0.3, 0.6, 160); tin(px - 0.15, y + h / 2 - 0.05, 0.3, 0.6, 160)
            }
            if quad {
                let m = max(3, jsRound(h / 0.65))
                for i in 0..<m {
                    let py = y - h / 2 + (Double(i) + 0.5) * h / Double(m)
                    tin(x - w / 2 - 0.55, py - 0.15, 0.6, 0.3, 160); tin(x + w / 2 - 0.05, py - 0.15, 0.6, 0.3, 160)
                }
            }
            body(x - w / 2, y - h / 2, w, h, "#141516", 255, 0.55)
            C.fillStyle = "#5d6166"; C.beginPath(); C.arc(x - w / 2 + 0.5, y + h / 2 - 0.5, 0.18, 0, 7); C.fill()
            C.save(); C.translate(x, y); C.scale(1, -1); C.fillStyle = "rgba(150,156,162,0.75)"
            C.font = "\(min(0.9, h * 0.22))px ui-monospace, Menlo, monospace"; C.textAlign = .center; C.textBaseline = .middle
            C.fillText(rand.pick(["RT8894", "ASM1074", "NCT6798", "ALC4080", "IT8795", "PI3EQX", "TPS5143", "UP9642"]), 0, -h * 0.12)
            C.fillText("\(rand.int(2140, 2552))", 0, h * 0.18)
            C.restore()
        }
        for _ in 0..<44 {
            let q = rand() < 0.4, w = rand.range(3, 7)
            let x = rand.range(10, BW - 10), y = rand.range(10, BH - 10)
            chip(x, y, w, q ? w : rand.range(2.5, 4.5), q)
        }

        // --- Mounting holes: a drilled hole in a ring of tinned ground vias ---
        for (hx, hy) in PCBoard.holes {
            let x = Double(hx) * 1000, y = Double(hy) * 1000
            C.fillStyle = "#9aa1a7"; C.beginPath(); C.arc(x, y, 4.2, 0, 7); C.fill()
            Hc.fillStyle = grey(124); Hc.beginPath(); Hc.arc(x, y, 4.2, 0, 7); Hc.fill()
            R.fillStyle = rmc(0.32, 1); R.beginPath(); R.arc(x, y, 4.2, 0, 7); R.fill()
            for i in 0..<8 {
                let a = Double(i) * Double.pi / 4
                C.fillStyle = "#0a0b0c"; C.beginPath(); C.arc(x + cos(a) * 3.2, y + sin(a) * 3.2, 0.3, 0, 7); C.fill()
            }
        }

        // --- Silkscreen: chalk-white ink, slightly proud ---
        let ink = "#cfd4d8"
        func silk(_ fn: (Ctx2D) -> Void) {
            for (g, style) in [(C, Paint.css(ink)), (Hc, grey(128)), (R, rmc(0.85))] { g.save(); g.fillStyle = style; g.strokeStyle = style; fn(g); g.restore() }
        }
        func text(_ str: String, _ x: Double, _ y: Double, _ size: Double = 1.5, _ rot: Double = 0, _ align: Ctx2D.Align = .left, _ weight: Int = 600) {
            silk { g in
                g.translate(x, y); g.rotate(rot); g.scale(1, -1)
                g.font = "\(weight) \(size)px ui-monospace, \"SF Mono\", Menlo, Consolas, monospace"; g.textAlign = align; g.textBaseline = .alphabetic
                g.fillText(str, 0, 0)
            }
        }
        func outline(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ lw: Double = 0.18) {
            silk { g in g.lineWidth = lw; g.strokeRect(x - w / 2, y - h / 2, w, h) }
        }

        // The styling every gaming board carries: long diagonal hairlines across the open areas, in a dim grey.
        for (g, style) in [(C, Paint.css("rgba(120,128,136,0.5)")), (R, rmc(0.8))] {
            g.save(); g.strokeStyle = style; g.lineWidth = 0.16
            for i in 0..<46 { let x = 150 + Double(i) * 2.6; g.beginPath(); g.moveTo(x, 4); g.lineTo(x + 92, 96); g.stroke() }
            for i in 0..<22 { let x = 205 + Double(i) * 2.6; g.beginPath(); g.moveTo(x, 232); g.lineTo(x + 40, 192); g.stroke() }
            g.restore()
        }
        text("DIORAMA", 204, 213, 9.5, 0, .left, 800)
        text("Z-SERIES  ·  ATX  ·  REV 1.02", 205, 207.5, 2.1)
        text("PCB-D790A", 262, 8, 1.8)
        text("MADE WITH LIGHT", 262, 5, 1.2)
        let bank = ["A", "A", "B", "B"], slot = [1, 2, 1, 2]
        for (i, x) in ramX.enumerated() { text("DIMM_\(bank[i])\(slot[i])", x - 1.6, 96, 1.5, Double.pi / 2, .right) }
        outline(cx, cy, 56, 56, 0.22); text("CPU_SOCKET", cx - 27, cy + 29.5, 1.5)
        text("CPU_FAN", cx + 20, 240.2, 1.4); text("CPU_OPT", cx + 36, 240.2, 1.4); text("AIO_PUMP", cx + 52, 240.2, 1.4)
        text("ATX_PWR", 283, 150, 1.4, Double.pi / 2); text("EPS_12V", 36, 242, 1.3, 0)
        let lanes = [16, 1, 16, 4]
        for (i, y) in PCBoard.pcieY.enumerated() { text("PCIE_X\(lanes[i])_\(i + 1)", 126, Double(y) * 1000 - 0.6, 1.4) }
        for (i, m) in PCBoard.m2.enumerated() {
            let mx = Double(m.x) * 1000, my = Double(m.y) * 1000
            outline(mx, my, Double(m.w) * 1000, Double(m.h) * 1000)
            text("M2_\(i + 1)  (SOCKET 3)  2280", mx - 44, my - 14.5, 1.2)
        }
        text("SATA6G_1-4", 289, 100, 1.3, Double.pi / 2); text("BAT1  CR2032", 222, 99, 1.2)
        text("F_PANEL", 262, 12.5, 1.3); text("F_USB3", 224, 12.5, 1.3); text("F_AUDIO", 18, 3, 1.3); text("ARGB_1", 198, 3, 1.3); text("SYS_FAN1", 150, 3, 1.3)
        text("PWR", 268, 3.2, 1.1); text("RST", 276, 3.2, 1.1); text("CLR_CMOS", 244, 3.2, 1.1)
        // Reference designators beside random parts.
        for _ in 0..<260 {
            let name = "\(rand.pick(["C", "R", "U", "L", "Q", "D", "FB"]))\(rand.int(1, 980))"
            let x = rand.range(6, BW - 12), y = rand.range(6, BH - 6)
            text(name, x, y, 0.85, rand() < 0.3 ? Double.pi / 2 : 0)
        }
        // Pin-1 marks and polarity bars. (As on the web, each of the three maps draws its own places.)
        for _ in 0..<90 {
            silk { g in
                let x = rand.range(6, BW - 6), y = rand.range(6, BH - 6)
                g.beginPath(); g.arc(x, y, 0.2, 0, 7); g.fill()
            }
        }

        // --- Textures ---
        return (Tex(col, srgb: true), Tex(pcNormalFromHeight(hgt, MM_PER_LEVEL, 1 / PX), srgb: false), Tex(rm, srgb: false))
    }
}

/// A tangent-space normal map from a height canvas. `mmPerLevel` is what one grey level is worth in height and
/// `mmPerPixel` the map's scale, so the slopes are the real ones. The height is softened by a pixel first: a
/// printed edge is not a cliff, and a one-pixel step would alias.
func pcNormalFromHeight(_ height: Canvas, _ mmPerLevel: Double, _ mmPerPixel: Double) -> Canvas {
    let w = height.width, h = height.height
    // The web's `filter = 'blur(0.8px)'`: a Gaussian of 0.8 px standard deviation, done here on the pixels (the
    // height map is grey and opaque, so one channel is all of it).
    let sigma = 0.8, radius = 3
    var kernel = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
    let ksum = kernel.reduce(0, +)
    kernel = kernel.map { $0 / ksum }
    let srcBytes = height.data
    var tmp = [Float](repeating: 0, count: w * h), src = [Float](repeating: 0, count: w * h)
    tmp.withUnsafeMutableBufferPointer { t in
        let tp = t.baseAddress!
        DispatchQueue.concurrentPerform(iterations: h) { y in
            let row = y * w
            for x in 0..<w {
                var s: Float = 0
                for k in -radius...radius { s += Float(srcBytes[(row + min(w - 1, max(0, x + k))) * 4]) * kernel[k + radius] }
                tp[row + x] = s
            }
        }
    }
    src.withUnsafeMutableBufferPointer { o in
        let op = o.baseAddress!
        tmp.withUnsafeBufferPointer { t in
            let tp = t.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    var s: Float = 0
                    for k in -radius...radius { s += tp[min(h - 1, max(0, y + k)) * w + x] * kernel[k + radius] }
                    // What getImageData would hand back: whole levels.
                    op[y * w + x] = (s + 0.5).rounded(.down)
                }
            }
        }
    }
    let out = Canvas(w, h)
    let d = out.data
    let k = Float(mmPerLevel / (2 * mmPerPixel))
    src.withUnsafeBufferPointer { s in
        let sp = s.baseAddress!
        DispatchQueue.concurrentPerform(iterations: h) { y in
            let yu = max(0, y - 1) * w, yd = min(h - 1, y + 1) * w, row = y * w
            for x in 0..<w {
                let dx: Float = (sp[row + min(w - 1, x + 1)] - sp[row + max(0, x - 1)]) * k
                let dy: Float = (sp[yu + x] - sp[yd + x]) * k // canvas y runs down, the texture's v runs up
                let l: Float = 1 / (dx * dx + dy * dy + 1).squareRoot()
                let o: Int = (row + x) * 4
                let r: Float = ((-dx * l * 0.5 + 0.5) * 255).rounded(), gr: Float = ((-dy * l * 0.5 + 0.5) * 255).rounded()
                let bl: Float = ((l * 0.5 + 0.5) * 255).rounded()
                d[o] = UInt8(clamp(r, 0, 255))
                d[o + 1] = UInt8(clamp(gr, 0, 255))
                d[o + 2] = UInt8(clamp(bl, 0, 255))
                d[o + 3] = 255
            }
        }
    }
    return out
}

/// One line of a label: `size` is a fraction of the label's height, `y` runs 0 (top) to 1 (bottom).
struct PCLabelLine {
    var text: String
    var size = 0.5
    var x = 0.5
    var y = 0.5
    var align = Ctx2D.Align.center
    var weight = 700
    var spacing = 0.0
    var colour: String?
    var font: String?
}

/// A printed label or a lit legend: lines of text on a canvas, as a texture.
/// `bg` is a css colour, or nil for transparent; `draw` paints under the text.
func pcLabel(_ lines: [PCLabelLine], w: Int = 1024, h: Int = 256, bg: String? = nil, colour: String = "#e8ecef",
             draw: ((Ctx2D, Double, Double) -> Void)? = nil) -> Tex {
    let c = Canvas(w, h)
    let g = c.context2D
    let W = Double(w), H = Double(h)
    if let bg { g.fillStyle = .css(bg); g.fillRect(0, 0, W, H) }
    draw?(g, W, H)
    for l in lines {
        g.fillStyle = .css(l.colour ?? colour)
        g.font = "\(l.weight) \(jsRound(l.size * H))px \(l.font ?? "\"Helvetica Neue\", Helvetica, Arial, sans-serif")"
        g.textAlign = l.align; g.textBaseline = .middle
        if l.spacing != 0 { g.letterSpacing = l.spacing * H }
        g.fillText(l.text, l.x * W, l.y * H)
        g.letterSpacing = 0
    }
    return Tex(c, srgb: true)
}
