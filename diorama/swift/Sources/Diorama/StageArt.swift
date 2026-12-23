import Foundation
import simd

// Diorama — the paper theatre's scenery and players: each a piece of card, cut to an outline and painted
// (stageart.js).
//
// A toy theatre's pieces are printed sheets pasted to card and cut out. Here the same outline does both jobs:
// a Pen records it once (in millimetres, x from the piece's middle, y up from its foot), and it is replayed
// as the card's geometry (extruded 1.2 mm, so it has an edge and throws a shadow) and as the clip the paint
// is laid inside. The painting is done with canvas strokes in the same millimetres, then given the grain of
// paper and the darker line a blade leaves along a cut edge.
//
// A player made of several cards (the ship: hull, masts, sails) is a few of these a fraction of a millimetre apart.

private let MM: Float = 0.001
private let TAU2 = Double.pi * 2
private let SERIF = "Georgia, \"Times New Roman\", serif"

/// The web version's `makeRand` (pcboard.js): mulberry32, which is what `Seeded` is.
private typealias Rnd = () -> Double
private func makeRand(_ seed: Int) -> Rnd { let s = Seeded(seed); return { s.next() } }

/// A piece of painted card: its geometry and its paint.
struct StageCard {
    let geo: GPUMesh
    let map: Tex
}

/// An outline, recorded. Each M starts a new closed piece.
final class StagePen {
    enum Cmd {
        case M(Double, Double), L(Double, Double), Q(Double, Double, Double, Double), C(Double, Double, Double, Double, Double, Double)
    }
    var c: [Cmd] = []

    init() {}
    @discardableResult func M(_ x: Double, _ y: Double) -> StagePen { c.append(.M(x, y)); return self }
    @discardableResult func L(_ x: Double, _ y: Double) -> StagePen { c.append(.L(x, y)); return self }
    @discardableResult func Q(_ a: Double, _ b: Double, _ x: Double, _ y: Double) -> StagePen { c.append(.Q(a, b, x, y)); return self }
    @discardableResult func C(_ a: Double, _ b: Double, _ c2: Double, _ d: Double, _ x: Double, _ y: Double) -> StagePen {
        c.append(.C(a, b, c2, d, x, y)); return self
    }
    @discardableResult func poly(_ pts: [[Double]]) -> StagePen {
        for (i, p) in pts.enumerated() { if i > 0 { L(p[0], p[1]) } else { M(p[0], p[1]) } }
        return self
    }
    @discardableResult func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> StagePen {
        poly([[x, y], [x + w, y], [x + w, y + h], [x, y + h]])
    }
    @discardableResult func circle(_ cx: Double, _ cy: Double, _ r: Double, _ n: Int = 28) -> StagePen {
        for i in 0..<n {
            let a = Double(i) / Double(n) * TAU2
            if i > 0 { L(cx + cos(a) * r, cy + sin(a) * r) } else { M(cx + cos(a) * r, cy + sin(a) * r) }
        }
        return self
    }

    /// As shapes, in metres.
    func shapes() -> [Shape2] {
        var out: [Shape2] = []
        var s: Shape2?
        func m(_ v: Double) -> Float { Float(v) * MM }
        for cmd in c {
            switch cmd {
            case let .M(x, y): let n = Shape2(); out.append(n); n.moveTo(m(x), m(y)); s = n
            case let .L(x, y): s?.lineTo(m(x), m(y))
            case let .Q(a, b, x, y): s?.quadraticCurveTo(m(a), m(b), m(x), m(y))
            case let .C(a, b, c2, d, x, y): s?.bezierCurveTo(m(a), m(b), m(c2), m(d), m(x), m(y))
            }
        }
        return out
    }

    /// Onto a canvas whose units are millimetres.
    func trace(_ g: Ctx2D) {
        g.beginPath()
        var open = false
        for cmd in c {
            switch cmd {
            case let .M(x, y): if open { g.closePath() }; g.moveTo(x, y); open = true
            case let .L(x, y): g.lineTo(x, y)
            case let .Q(a, b, x, y): g.quadraticCurveTo(a, b, x, y)
            case let .C(a, b, c2, d, x, y): g.bezierCurveTo(a, b, c2, d, x, y)
            }
        }
        if open { g.closePath() }
    }
}

private var grain: Canvas?
private func paperGrain() -> Canvas {
    if let grain { return grain }
    let c = Canvas(256, 256)
    let g = c.context2D, rand = makeRand(9)
    var img = g.createImageData(256, 256)
    for i in stride(from: 0, to: img.data.count, by: 4) {
        let v: UInt8 = rand() < 0.5 ? 0 : 255
        img.data[i] = v; img.data[i + 1] = v; img.data[i + 2] = v
        img.data[i + 3] = UInt8((rand() * 22).rounded(.toNearestOrEven)) // as a Uint8ClampedArray rounds
    }
    g.putImageData(img, 0, 0)
    for _ in 0..<160 {
        let r = rand() < 0.5 ? 255 : 60, gr = rand() < 0.5 ? 250 : 40
        g.strokeStyle = .css("rgba(\(r),\(gr),230,0.05)"); g.lineWidth = 1; g.beginPath()
        let x = rand() * 256, y = rand() * 256
        g.moveTo(x, y)
        let x1 = x + rand() * 40 - 20
        let y1 = y + rand() * 8 - 4
        g.lineTo(x1, y1); g.stroke()
    }
    grain = c
    return c
}

/// A piece of painted card. `w`, `h`: its box in mm (x from -w/2 to w/2, y from 0 to h); `pen`: its outline;
/// `holes`: a Pen of openings; `paint(g)`: draws inside it, in mm with y up; `base`: the ground colour.
func stageCard(w: Double, h: Double, pen: StagePen, holes: StagePen? = nil, base: String = "#d8d2c0", ppm ppmAsked: Double = 4,
               thick: Double = 1.2, paint: ((Ctx2D) -> Void)? = nil) -> StageCard {
    let ppm = min(ppmAsked, 2048 / w, 2048 / h)
    let c = Canvas(Int((w * ppm).rounded(.up)), Int((h * ppm).rounded(.up)))
    let g = c.context2D
    g.setTransform(ppm, 0, 0, -ppm, Double(c.width) / 2, Double(c.height))
    g.save()
    pen.trace(g); g.clip()
    g.fillStyle = .css(base); g.fillRect(-w, -h, 3 * w, 3 * h)
    paint?(g)
    // The blade's line along the cut edge, and a lighter one just inside it.
    g.lineJoin = .round
    pen.trace(g); g.strokeStyle = "rgba(30,20,10,0.5)"; g.lineWidth = 1.1; g.stroke()
    if let holes { holes.trace(g); g.stroke() }
    g.restore()
    g.setTransform(1, 0, 0, 1, 0, 0); g.globalCompositeOperation = "source-atop"
    g.fillStyle = .pattern(paperGrain()); g.fillRect(0, 0, Double(c.width), Double(c.height))
    let map = Tex(c, srgb: true)
    let shapes = pen.shapes()
    if let holes, let first = shapes.first { for hole in holes.shapes() { first.holes.append(hole.outline) } }
    let t = Float(thick) * MM
    var geo = Geometry.extrude(shapes, depth: t, curveSegments: 10).translated(V3(0, 0, -t / 2))
    let fw = Float(w), fh = Float(h)
    for i in geo.positions.indices {
        let p = geo.positions[i]
        geo.uvs[i] = V2((p.x / MM + fw / 2) / fw, p.y / MM / fh)
    }
    return StageCard(geo: geo.upload(), map: map)
}

// Painting helpers: all in mm with y up.
private func fill(_ g: Ctx2D, _ colour: String, _ pen: StagePen) { pen.trace(g); g.fillStyle = .css(colour); g.fill() }

private func line(_ g: Ctx2D, _ colour: String, _ width: Double, _ pts: [[Double]]) {
    g.strokeStyle = .css(colour); g.lineWidth = width; g.lineCap = .round; g.lineJoin = .round; g.beginPath()
    for (i, p) in pts.enumerated() { if i > 0 { g.lineTo(p[0], p[1]) } else { g.moveTo(p[0], p[1]) } }
    g.stroke()
}

private func wash(_ g: Ctx2D, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ stops: [String], _ across: Bool = false) {
    let b = across ? g.createLinearGradient(x, 0, x + w, 0) : g.createLinearGradient(0, y, 0, y + h)
    for (i, s) in stops.enumerated() { b.addColorStop(Double(i) / Double(stops.count - 1), s) }
    g.fillStyle = .gradient(b); g.fillRect(x, y, w, h)
}

private func dot(_ g: Ctx2D, _ colour: String, _ x: Double, _ y: Double, _ r: Double) {
    g.fillStyle = .css(colour); g.beginPath(); g.arc(x, y, r, 0, TAU2); g.fill()
}

/// Text, the right way up (the canvas's y is flipped).
private func text(_ g: Ctx2D, _ s: String, _ x: Double, _ y: Double, _ size: Double, _ colour: String, _ weight: Int = 700, _ style: String = "") {
    g.save(); g.translate(x, y); g.scale(1, -1)
    g.font = "\(style) \(weight) \(size)px \(SERIF)"; g.fillStyle = .css(colour); g.textAlign = .center; g.textBaseline = .middle
    g.fillText(s, 0, 0); g.restore()
}

/// Loose brush marks, to keep a flat colour from looking printed. (`n` need not be whole, as on the web.)
private func brush(_ g: Ctx2D, _ rand: Rnd, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ colour: String, _ n: Double) {
    g.strokeStyle = .css(colour); g.lineCap = .round
    var i = 0.0
    while i < n {
        g.lineWidth = 0.3 + rand() * 0.9
        let bx = x + rand() * w, by = y + rand() * h, len = 4 + rand() * 14
        g.beginPath(); g.moveTo(bx, by)
        let cy = by + rand() * 2 - 1
        let ey = by + rand() * 1.6 - 0.8
        g.quadraticCurveTo(bx + len / 2, cy, bx + len, ey); g.stroke()
        i += 1
    }
}

/// The painted pieces (stageart.js's exports).
enum StageArt {
    // ---------------------------------------------------------------------------------------------------------
    // The sea
    // ---------------------------------------------------------------------------------------------------------

    /// A row of cut waves `w` mm long: crests `amp` high every `step` mm, on a body `body` deep.
    static func waves(w: Double = 700, amp: Double = 14, step: Double = 46, body: Double = 30, deep: String = "#16465e", top: String = "#3f8fa6",
                      seed: Int = 1) -> StageCard {
        let pen = StagePen(), rand = makeRand(seed)
        var crest: [(Double, Double)] = []
        pen.M(-w / 2, 0).L(-w / 2, body)
        var x = -w / 2
        while x < w / 2 - 1 {
            let a = amp * (0.8 + rand() * 0.4), b = body
            pen.C(x + step * 0.3, b, x + step * 0.42, b + a, x + step * 0.68, b + a)
            pen.Q(x + step * 0.92, b + a * 0.98, x + step * 0.86, b + a * 0.5)
            pen.Q(x + step * 0.82, b + a * 0.15, x + step, b)
            crest.append((x, a))
            x += step
        }
        pen.L(w / 2, 0)
        return stageCard(w: w, h: body + amp * 1.3, pen: pen, base: deep) { g in
            wash(g, -w / 2, 0, w, body + amp * 1.3, [deep, deep, top, top])
            brush(g, rand, -w / 2, 2, w, body, "rgba(255,255,255,0.1)", w / 3); brush(g, rand, -w / 2, 2, w, body * 0.8, "rgba(0,20,40,0.2)", w / 3)
            for (x, a) in crest {
                // Foam along the crest and down its curl, and the scroll inside the hollow.
                line(g, "rgba(244,250,248,0.95)", 2.2, [[x + step * 0.36, body + a * 0.72], [x + step * 0.52, body + a * 0.93], [x + step * 0.7, body + a - 1.2],
                                                        [x + step * 0.86, body + a * 0.82], [x + step * 0.84, body + a * 0.5]])
                line(g, "rgba(244,250,248,0.55)", 1, [[x + step * 0.2, body + a * 0.12], [x + step * 0.42, body + a * 0.42], [x + step * 0.62, body + a * 0.62]])
                g.strokeStyle = "rgba(8,36,56,0.55)"; g.lineWidth = 1; g.beginPath(); g.arc(x + step * 0.74, body + a * 0.42, a * 0.22, 0.4, 5); g.stroke()
                let y0 = body - 6 - rand() * 8
                let y1 = body - 4 - rand() * 8
                let y2 = body - 7 - rand() * 8
                line(g, "rgba(244,250,248,0.4)", 0.8, [[x + step * 0.05, y0], [x + step * 0.3, y1], [x + step * 0.55, y2]])
            }
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // The Petrel
    // ---------------------------------------------------------------------------------------------------------

    struct ShipPart { let card: StageCard; let z: Float }

    /// The ship, as layers back to front: each a card and its z (mm). About 150 mm from bowsprit to stern, 125 tall.
    static func ship() -> [ShipPart] {
        var parts: [ShipPart] = []
        func add(_ z: Float, pen: StagePen, base: String, paint: @escaping (Ctx2D) -> Void) {
            parts.append(ShipPart(card: stageCard(w: 170, h: 130, pen: pen, base: base, paint: paint), z: z))
        }
        let masts: [(Double, [Double])] = [(-26, [52, 78, 100]), (15, [50, 78, 104])]
        // Masts, yards and the bowsprit.
        let spars = StagePen().rect(-27.2, 22, 2.4, 96).rect(13.8, 22, 2.4, 104).poly([[40, 27], [78, 37], [78, 38.6], [40, 30]])
        for (mx, ys) in masts { for (i, y) in ys.enumerated() { let k = Double(i); spars.rect(mx - 21 + k * 3.5, y, 42 - k * 7, 1.5) } }
        add(-0.5, pen: spars, base: "#5a3d24") { g in wash(g, -85, 0, 170, 130, ["#3e2a18", "#6b4a2c", "#3e2a18"], true) }
        // Sails: three on each mast, bellied to starboard, and two jibs.
        let sails = StagePen()
        var seams: [(Double, Double, Double, Double)] = []
        for (mx, ys) in masts {
            for (i, y) in ys.enumerated() {
                let hw = 20 - Double(i) * 3.5, top = (i + 1 < ys.count ? ys[i + 1] : y + 15) - 2.5, tw = hw - 3
                sails.M(mx - hw, y + 1).Q(mx + 6, y - 3.5, mx + hw, y + 1).Q(mx + hw + 4, (y + top) / 2, mx + tw, top).L(mx - tw, top)
                sails.Q(mx - hw + 3.5, (y + top) / 2, mx - hw, y + 1)
                seams.append((mx, y, top, hw))
            }
        }
        // The jibs are their own card: where two pieces of one outline overlap, the paint has nothing to lie on.
        add(0.0, pen: StagePen().M(32, 100).Q(50, 66, 76, 38).L(40, 44).L(32, 100), base: "#e9dfc4") { g in
            wash(g, -85, 0, 170, 130, ["#d9c9a4", "#f6eedb", "#e6d9b8"], true); line(g, "rgba(120,96,60,0.35)", 0.4, [[36, 92], [66, 44]])
        }
        add(0.15, pen: StagePen().M(22, 122).Q(44, 84, 60, 47).L(27, 54).L(22, 122), base: "#efe6cf") { g in
            wash(g, -85, 0, 170, 130, ["#e0d2b0", "#fbf6e8", "#e6d9b8"], true); line(g, "rgba(120,96,60,0.35)", 0.4, [[26, 110], [50, 52]])
        }
        add(0.3, pen: sails, base: "#efe6cf") { g in
            wash(g, -85, 0, 170, 130, ["#d9c9a4", "#f6eedb", "#fbf6e8", "#e6d9b8"], true)
            for (mx, y, top, hw) in seams {
                for k in -2...2 { let kk = Double(k); line(g, "rgba(120,96,60,0.35)", 0.4, [[mx + kk * hw * 0.38, y], [mx + kk * hw * 0.36 + 1.5, top]]) }
                line(g, "rgba(120,96,60,0.3)", 0.4, [[mx - hw, (y + top) / 2 - 2], [mx + hw + 2, (y + top) / 2 - 2]])
            }
        }
        // The hull: a dark side with an ochre strake, a row of ports, the stern's windows and the figurehead's curl.
        let hull = StagePen().M(-56, 34).L(-58, 20).Q(-54, 9, -40, 7).L(34, 7).Q(50, 9, 58, 22).Q(62, 28, 68, 31).L(60, 31).L(46, 25).L(-34, 25).L(-34, 34).L(-56, 34)
        add(0.9, pen: hull, base: "#2c211a") { g in
            wash(g, -85, 0, 170, 40, ["#5b1f18", "#5b1f18", "#231a15", "#2c211a"])                       // red below the waterline
            fill(g, "#c69a3c", StagePen().poly([[-58, 19.5], [58, 21.5], [58, 24], [-58, 22]]))
            for i in 0..<7 {
                let k = Double(i)
                fill(g, "#0b0908", StagePen().rect(-36 + k * 11, 14.5, 4.2, 4)); line(g, "#8d6a2a", 0.4, [[-36 + k * 11, 18.9], [-31.8 + k * 11, 18.9]])
            }
            for i in 0..<3 { fill(g, "#e9c56a", StagePen().rect(-54 + Double(i) * 5.2, 26.5, 3.4, 4.6)) }
            line(g, "#c69a3c", 0.7, [[-56, 33.2], [-34.5, 33.2]]); line(g, "#c69a3c", 1, [[58, 23], [63, 27], [66, 30.5]])
            var y = 9.0
            while y < 20 { line(g, "rgba(0,0,0,0.3)", 0.3, [[-56, y], [56, y + 1]]); y += 2.6 }
        }
        // The pennant and the ensign.
        let flags = StagePen().poly([[16.2, 126.5], [-6, 124], [-1, 122.6], [-6, 121.4], [16.2, 119.5]]).poly([[-58.5, 34], [-58.5, 47], [-72, 46], [-72, 38]])
            .rect(-59, 34, 1, 14)
        add(1.2, pen: flags, base: "#b3261c") { g in
            fill(g, "#f3ead3", StagePen().poly([[-72, 41], [-58.5, 41.6], [-58.5, 43.6], [-72, 43]])); fill(g, "#3e2a18", StagePen().rect(-59, 34, 1, 14))
        }
        return parts
    }

    // ---------------------------------------------------------------------------------------------------------
    // Sky pieces
    // ---------------------------------------------------------------------------------------------------------

    static func sun() -> StageCard {
        let pen = StagePen(), n = 16
        for i in 0..<(n * 2) {
            let a = Double(i) / Double(n * 2) * TAU2, r: Double = i % 2 != 0 ? 24 : (i % 4 != 0 ? 37 : 43)
            if i > 0 { pen.L(cos(a) * r, 45 + sin(a) * r) } else { pen.M(cos(a) * r, 45 + sin(a) * r) }
        }
        return stageCard(w: 90, h: 90, pen: pen, base: "#e6ae2e") { g in
            let b = g.createRadialGradient(0, 45, 4, 0, 45, 44); b.addColorStop(0, "#fff2b0"); b.addColorStop(0.5, "#f1c13f"); b.addColorStop(1, "#c9781c")
            g.fillStyle = .gradient(b); g.fillRect(-45, 0, 90, 90)
            g.strokeStyle = "#a65a12"; g.lineWidth = 0.8; g.beginPath(); g.arc(0, 45, 23, 0, TAU2); g.stroke()
            // A face, as the old woodcuts gave it one.
            for s in [-1.0, 1.0] {
                line(g, "#7a3f0c", 0.9, [[s * 13, 52], [s * 9, 54], [s * 5, 52]]); dot(g, "#7a3f0c", s * 9, 50.3, 1.5); dot(g, "rgba(214,96,40,0.5)", s * 13, 41, 3.6)
            }
            line(g, "#7a3f0c", 0.9, [[0, 49], [-2, 43], [1.5, 42.5]])
            g.strokeStyle = "#7a3f0c"; g.lineWidth = 1; g.beginPath(); g.arc(0, 43, 10, Double.pi * 1.2, Double.pi * 1.8); g.stroke()
        }
    }

    static func moon() -> StageCard {
        let pen = StagePen().M(8, 4).C(-34, 0, -40, 62, 6, 70).C(-18, 56, -18, 20, 8, 4)
        return stageCard(w: 70, h: 74, pen: pen, base: "#f3ecd2") { g in
            wash(g, -35, 0, 70, 74, ["#d8cfae", "#fbf7e6", "#e9e1c2"], true)
            dot(g, "#6b6248", -13, 42, 1.3); line(g, "#6b6248", 0.7, [[-17, 46.5], [-13, 47.5], [-9.5, 46]]); line(g, "#6b6248", 0.7, [[-14, 28], [-9, 26], [-5.5, 27.5]])
            for (x, y, r) in [(-22.0, 30.0, 2.4), (-20, 54, 1.8), (-12, 16, 1.5)] { dot(g, "rgba(120,110,80,0.2)", x, y, r) }
        }
    }

    static func star() -> StageCard {
        let pen = StagePen()
        for i in 0..<10 {
            let a = Double(i) / 10 * TAU2 + Double.pi / 2, r = i % 2 != 0 ? 2.6 : 6.5
            if i > 0 { pen.L(cos(a) * r, 6.5 + sin(a) * r) } else { pen.M(cos(a) * r, 6.5 + sin(a) * r) }
        }
        return stageCard(w: 14, h: 14, pen: pen, base: "#f4dc8a", ppm: 8, thick: 0.6) { g in dot(g, "#fffbe0", 0, 6.5, 2.4) }
    }

    /// A cloud `w` mm long. `dark` makes it a storm cloud.
    static func cloud(_ w: Double, _ seed: Int, _ dark: Bool = false) -> StageCard {
        let rand = makeRand(seed), pen = StagePen(), h = w * 0.36
        var bumps: [(Double, Double, Double)] = []
        pen.M(-w / 2 + 6, 3).Q(-w / 2 - 2, 4, -w / 2 + 3, h * 0.3)
        var x = -w / 2 + 3
        while x < w / 2 - 12 {
            let bw = w * (0.16 + rand() * 0.14)
            let bh = h * (0.55 + rand() * 0.45) * (1 - abs((x + bw / 2) / w) * 0.9)
            pen.C(x - 2, h * 0.3 + bh, x + bw + 2, h * 0.3 + bh * 1.05, x + bw, h * 0.3 + bh * 0.1)
            bumps.append((x + bw / 2, h * 0.3 + bh * 0.5, bw * 0.5)); x += bw
        }
        pen.Q(w / 2 + 3, 5, w / 2 - 6, 3)
        if dark { for i in 0..<5 { let k = Double(i); pen.Q(w / 2 - 6 - (k + 0.5) * (w - 12) / 5, -3 * Double(i % 2) + 1, w / 2 - 6 - (k + 1) * (w - 12) / 5, 3) } }
        return stageCard(w: w + 8, h: h * 1.4, pen: pen, base: dark ? "#3b4250" : "#f4f1ea") { g in
            wash(g, -w, -4, 2 * w, h * 1.5, dark ? ["#1c2029", "#3a414f", "#6a7180"] : ["#b9c6d6", "#f1f0ec", "#ffffff"])
            for (bx, by, r) in bumps {
                g.strokeStyle = dark ? "rgba(170,180,196,0.5)" : "rgba(150,168,190,0.6)"; g.lineWidth = 0.7; g.beginPath(); g.arc(bx, by - r * 0.5, r * 0.8, 0.5, 2.5); g.stroke()
            }
        }
    }

    /// A gull, wings up.
    static func gull() -> StageCard {
        let pen = StagePen().M(0, 3).Q(-7, 10, -15, 7.5).Q(-8, 7.5, -2, 1.5).L(0, 0).L(2, 1.5).Q(8, 7.5, 15, 7.5).Q(7, 10, 0, 3)
        return stageCard(w: 32, h: 11, pen: pen, base: "#f6f4ee", ppm: 8, thick: 0.6) { g in
            fill(g, "#3c4048", StagePen().poly([[-15, 7.5], [-11, 8.6], [-10, 7.4]])); fill(g, "#3c4048", StagePen().poly([[15, 7.5], [11, 8.6], [10, 7.4]]))
        }
    }

    /// A fork of lightning, to be dropped in from the flies.
    static func bolt() -> StageCard {
        let pen = StagePen().poly([[2, 190], [14, 190], [-2, 128], [12, 132], [-10, 64], [4, 70], [-14, 0], [-8, 84], [-20, 78], [-6, 146], [-16, 142]])
        return stageCard(w: 44, h: 190, pen: pen, base: "#fff6c4") { g in wash(g, -22, 0, 44, 190, ["#ffffff", "#ffe98a", "#fff9d8"], true) }
    }

    // ---------------------------------------------------------------------------------------------------------
    // The harbour
    // ---------------------------------------------------------------------------------------------------------

    struct Town { let card: StageCard; let windows: [(Double, Double)] }

    /// The town: a row of gabled houses with a church among them, as one flat. Returns the card and where its windows are (mm).
    static func town() -> Town {
        struct House { let x: Double, w: Double, h: Double, roof: Double; let church: Bool; let colour: String; let stepped: Bool }
        let rand = makeRand(31), pen = StagePen()
        var houses: [House] = [], windows: [(Double, Double)] = []
        var x = -150.0
        pen.M(x, 0)
        let colours = ["#d9b98a", "#c9785a", "#e6d9b0", "#9fb3a6", "#d8a24a", "#b9c7d6", "#c98f8f", "#e8e0c8"]
        for i in 0..<9 {
            let church = i == 4
            let w = church ? 30 : 26 + rand() * 12
            let h = church ? 62 : 38 + rand() * 30
            let roof = church ? 58 : 12 + rand() * 12
            pen.L(x, h)
            if church { pen.L(x + w * 0.3, h).L(x + w * 0.3, h + 14).L(x + w / 2, h + roof).L(x + w * 0.7, h + 14).L(x + w * 0.7, h) }
            else if i % 3 == 1 { // a stepped gable
                pen.L(x, h + 2).L(x + w * 0.25, h + roof * 0.5).L(x + w * 0.25, h + roof).L(x + w * 0.75, h + roof).L(x + w * 0.75, h + roof * 0.5).L(x + w, h + 2)
            } else { pen.L(x + w / 2, h + roof) }
            pen.L(x + w, h)
            houses.append(House(x: x, w: w, h: h, roof: roof, church: church, colour: colours[i % colours.count], stepped: i % 3 == 1))
            x += w
        }
        pen.L(x, 0)
        let c = stageCard(w: 320, h: 130, pen: pen, base: "#d8c9a8") { g in
            for b in houses {
                wash(g, b.x, 0, b.w, b.h, [b.colour, b.colour, "#f2ead6"])
                let roof: StagePen
                if b.stepped {
                    roof = StagePen().poly([[b.x, b.h], [b.x, b.h + 2], [b.x + b.w * 0.25, b.h + b.roof * 0.5], [b.x + b.w * 0.25, b.h + b.roof], [b.x + b.w * 0.75, b.h + b.roof],
                                            [b.x + b.w * 0.75, b.h + b.roof * 0.5], [b.x + b.w, b.h + 2], [b.x + b.w, b.h]])
                } else if b.church {
                    roof = StagePen().poly([[b.x + b.w * 0.3, b.h + 14], [b.x + b.w / 2, b.h + b.roof], [b.x + b.w * 0.7, b.h + 14]])
                } else {
                    roof = StagePen().poly([[b.x, b.h], [b.x + b.w / 2, b.h + b.roof], [b.x + b.w, b.h]])
                }
                fill(g, b.church ? "#4f6672" : "#8a3f2e", roof)
                if b.church {
                    fill(g, "#cfc8b4", StagePen().rect(b.x + b.w * 0.3, b.h, b.w * 0.4, 14)); dot(g, "#f4ead0", b.x + b.w / 2, b.h + 7, 3.4)
                    line(g, "#3b3226", 0.5, [[b.x + b.w / 2, b.h + 7], [b.x + b.w / 2, b.h + 9.4]]); line(g, "#3b3226", 0.5, [[b.x + b.w / 2, b.h + 7], [b.x + b.w / 2 + 1.8, b.h + 7]])
                }
                line(g, "rgba(60,40,20,0.55)", 0.5, [[b.x, 0], [b.x, b.h]])
                let cols = max(2, Int((b.w / 11).rounded())), rows = max(2, Int(floor((b.h - 16) / 13)))
                for r in 0..<rows {
                    for k in 0..<cols {
                        let wx = b.x + (Double(k) + 0.5) * b.w / Double(cols) - 2.3, wy = 15 + Double(r) * 13
                        if r == 0 && k == cols / 2 { fill(g, "#4a2f1c", StagePen().rect(wx - 0.6, 0, 5.8, 12)); dot(g, "#d8b060", wx + 4, 6, 0.5); continue }
                        fill(g, "#22303c", StagePen().rect(wx, wy, 4.6, 7)); line(g, "#efe6cf", 0.4, [[wx + 2.3, wy], [wx + 2.3, wy + 7]]); line(g, "#efe6cf", 0.4, [[wx, wy + 3.5], [wx + 4.6, wy + 3.5]])
                        fill(g, "#efe6cf", StagePen().rect(wx - 0.6, wy - 1, 5.8, 0.9))
                        if rand() < 0.55 { windows.append((wx + 2.3, wy + 3.5)) }
                    }
                }
                brush(g, rand, b.x, 2, b.w, b.h - 4, "rgba(90,60,30,0.12)", 8)
            }
        }
        return Town(card: c, windows: windows)
    }

    static func lighthouse() -> StageCard {
        let pen = StagePen().M(-34, 0).Q(-30, 14, -17, 18).L(-10, 122).L(-13, 122).L(-13, 127).L(-8, 127).L(-8, 142).Q(0, 156, 8, 142).L(8, 127).L(13, 127).L(13, 122)
            .L(10, 122).L(17, 18).Q(32, 13, 40, 0)
        return stageCard(w: 84, h: 156, pen: pen, base: "#f1ebdc") { g in
            wash(g, -20, 18, 40, 106, ["#cfc8b6", "#fbf7ea", "#fbf7ea", "#bdb6a4"], true)
            for i in 0..<3 {
                let y = 30 + Double(i) * 34, k = (y - 18) * 0.067
                fill(g, "#b3261c", StagePen().poly([[-16.3 + k, y], [16.3 - k, y], [15.2 - k, y + 17], [-15.2 + k, y + 17]]))
            }
            wash(g, -20, 18, 40, 106, ["rgba(0,0,0,0.25)", "rgba(0,0,0,0)", "rgba(0,0,0,0)", "rgba(0,0,0,0.3)"], true)
            fill(g, "#2b2f36", StagePen().rect(-13, 122, 26, 5)); fill(g, "#f6dc7a", StagePen().rect(-8, 127, 16, 15)); fill(g, "#2b2f36", StagePen().M(-8, 142).Q(0, 156, 8, 142).L(-8, 142))
            for x in [-8, -2.7, 2.7, 7.4] { line(g, "#2b2f36", 0.7, [[x, 127], [x, 142]]) }
            fill(g, "#3b2a1c", StagePen().M(-3, 18).L(-3, 28).Q(0, 31, 3, 28).L(3, 18).L(-3, 18)); for y in [56.0, 92.0] { fill(g, "#22303c", StagePen().rect(-2, y, 4, 6)) }
            // The rock it stands on.
            fill(g, "#5c5a58", StagePen().M(-34, 0).Q(-30, 14, -17, 18).L(17, 18).Q(32, 13, 40, 0).L(-34, 0))
            brush(g, makeRand(2), -32, 1, 68, 14, "rgba(20,20,24,0.45)", 26); brush(g, makeRand(3), -30, 4, 60, 12, "rgba(210,210,200,0.3)", 14)
        }
    }

    /// The quay wall, 340 mm of it, with bollards and mooring rings.
    static func quay() -> StageCard {
        let pen = StagePen().M(-170, 0).L(-170, 30)
        for x in stride(from: -150.0, to: 160.0, by: 62.0) { pen.L(x - 4, 30).L(x - 4, 36).Q(x, 39, x + 4, 36).L(x + 4, 30) }
        pen.L(170, 30).L(170, 0)
        let rand = makeRand(8)
        return stageCard(w: 340, h: 40, pen: pen, base: "#9a9182") { g in
            wash(g, -170, 0, 340, 30, ["#4c4a44", "#8d8474", "#aaa08c"])
            for r in 0..<4 {
                let y = Double(r) * 7.4 + 1
                line(g, "rgba(40,36,30,0.5)", 0.4, [[-170, y], [170, y]])
                for x in stride(from: -170.0 + Double(r % 2) * 9, to: 170.0, by: 18.0) { line(g, "rgba(40,36,30,0.5)", 0.4, [[x, y], [x, Double(r) * 7.4 + 8.4]]) }
            }
            fill(g, "#c9bfa6", StagePen().rect(-170, 27, 340, 3)); brush(g, rand, -170, 1, 340, 10, "rgba(60,90,70,0.35)", 60)
            for x in stride(from: -150.0, to: 160.0, by: 62.0) {
                fill(g, "#2b2a28", StagePen().M(x - 4, 30).L(x - 4, 36).Q(x, 39, x + 4, 36).L(x + 4, 30).L(x - 4, 30))
                g.strokeStyle = "#3a2f20"; g.lineWidth = 0.9; g.beginPath(); g.arc(x + 31, 15, 2.6, 0, TAU2); g.stroke()
            }
        }
    }

    /// The painted panorama that is wound past behind the sea: 1.3 m of islands.
    static func panorama() -> StageCard {
        let rand = makeRand(12), pen = StagePen().M(-650, 0)
        var peaks: [(Double, Double, Double)] = []
        var x = -650.0
        while x < 650 {
            let gap = 40 + rand() * 90
            let w = 90 + rand() * 150
            let h = 22 + rand() * 44
            pen.L(x + gap, 0).L(x + gap, 2).C(x + gap + w * 0.2, 4, x + gap + w * 0.3, h, x + gap + w * 0.48, h)
            pen.C(x + gap + w * 0.62, h, x + gap + w * 0.8, 6, x + gap + w, 2).L(x + gap + w, 0)
            peaks.append((x + gap, w, h)); x += gap + w
        }
        pen.L(650, 0)
        return stageCard(w: 1300, h: 72, pen: pen, base: "#7f9c9a") { g in
            wash(g, -650, 0, 1300, 72, ["#52757a", "#8fae9e", "#c9c79a"])
            for (x, w, h) in peaks {
                brush(g, rand, x, 2, w, h * 0.7, "rgba(40,80,60,0.4)", w / 4)
                var i = 0
                while i < 3 && h > 30 {
                    let px = x + w * (0.2 + rand() * 0.6)
                    line(g, "#4b3a26", 0.6, [[px, 2], [px + 1, 10]])
                    for k in 0..<5 { let a = Double(k) * 1.2 + 0.4; line(g, "#2f5a3a", 0.7, [[px + 1, 10], [px + 1 + cos(a) * 5, 10 + sin(a) * 3.4]]) }
                    i += 1
                }
                fill(g, "rgba(236,224,180,0.8)", StagePen().poly([[x + 4, 0], [x + w - 4, 0], [x + w - 10, 2.4], [x + 10, 2.4]]))
            }
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // What comes up out of the sea
    // ---------------------------------------------------------------------------------------------------------

    struct Serpent { let head: StageCard, hump: StageCard, tail: StageCard }

    /// The serpent's pieces: head, hump, tail.
    static func serpent() -> Serpent {
        func scales(_ g: Ctx2D, _ x0: Double, _ y0: Double, _ w: Double, _ h: Double) {
            g.strokeStyle = "rgba(12,50,36,0.6)"; g.lineWidth = 0.5
            var y = y0
            while y < y0 + h {
                var x = x0 + (y / 3.2).truncatingRemainder(dividingBy: 2) * 2.2
                while x < x0 + w { g.beginPath(); g.arc(x, y, 2.3, Double.pi, TAU2); g.stroke(); x += 4.4 }
                y += 3.2
            }
        }
        let skin = ["#1d5a40", "#3f9a62", "#bfd88a"]
        let hump = StagePen().M(-44, 0).C(-40, 44, -18, 58, 0, 58).C(18, 58, 40, 44, 44, 0).L(26, 0).C(22, 28, 12, 36, 0, 36).C(-12, 36, -22, 28, -26, 0)
        for i in -3...3 {
            let a = Double.pi / 2 - Double(i) * 0.33, r = 57.0
            hump.M(cos(a - 0.12) * r, sin(a - 0.12) * r).L(cos(a) * (r + 9), sin(a) * (r + 9) + 1).L(cos(a + 0.12) * r, sin(a + 0.12) * r)
        }
        let head = StagePen().M(-16, 0).C(-22, 50, -30, 80, -8, 104).C(4, 118, 30, 122, 52, 112).Q(62, 108, 60, 102).L(34, 98).L(58, 94).Q(60, 88, 50, 86)
            .C(30, 84, 18, 80, 14, 64).C(10, 44, 12, 20, 12, 0)
        head.M(-10, 104).L(-22, 122).L(-2, 112).M(4, 114).L(2, 132).L(16, 118).M(-22, 84).L(-36, 96).L(-22, 96)
        let tail = StagePen().M(-10, 0).C(-12, 30, -4, 52, 14, 60).L(34, 76).L(26, 56).L(44, 54).C(22, 46, 12, 28, 10, 0)
        func paint(_ w: Double, _ h: Double, _ extra: ((Ctx2D) -> Void)? = nil) -> (Ctx2D) -> Void {
            return { g in
                wash(g, -w / 2, 0, w, h, skin, false); scales(g, -w / 2, 0, w, h)
                wash(g, -w / 2, 0, w, h, ["rgba(0,20,10,0.35)", "rgba(0,0,0,0)", "rgba(255,255,220,0.12)"], true); extra?(g)
            }
        }
        return Serpent(
            head: stageCard(w: 130, h: 134, pen: head, base: skin[1], paint: paint(130, 134) { g in
                dot(g, "#f6e27a", 28, 106, 4.6); fill(g, "#141008", StagePen().poly([[28, 110], [29.2, 106], [28, 102], [26.8, 106]])); line(g, "#0d2a1c", 0.9, [[20, 111], [28, 113.5], [36, 111]])
                fill(g, "#7a1410", StagePen().poly([[34, 98], [58, 94], [50, 86.5], [30, 90]]))
                for i in 0..<5 { let k = Double(i); fill(g, "#f6f0dc", StagePen().poly([[36 + k * 4.4, 97.6 - k * 0.7], [38 + k * 4.4, 93.4 - k * 0.6], [40 + k * 4.4, 96.9 - k * 0.7]])) }
                dot(g, "#0d2a1c", 54, 108, 0.9); fill(g, "#c7422c", StagePen().poly([[-10, 104], [-22, 122], [-2, 112]])); fill(g, "#c7422c", StagePen().poly([[4, 114], [2, 132], [16, 118]]))
                fill(g, "#c7422c", StagePen().poly([[-22, 84], [-36, 96], [-22, 96]]))
                fill(g, "rgba(230,236,170,0.6)", StagePen().M(6, 0).C(6, 30, 6, 60, 12, 78).L(14, 64).C(10, 44, 12, 20, 12, 0).L(6, 0))
            }),
            hump: stageCard(w: 100, h: 70, pen: hump, base: skin[1], paint: paint(100, 70)),
            tail: stageCard(w: 100, h: 80, pen: tail, base: skin[1], paint: paint(100, 80) { g in
                fill(g, "#c7422c", StagePen().poly([[14, 60], [34, 76], [26, 56], [44, 54], [22, 48]]))
            }))
    }

    struct Whale { let body: StageCard, fluke: StageCard, spout: StageCard }

    /// The whale: body, fluke, spout.
    static func whale() -> Whale {
        let body = StagePen().M(-120, 0).C(-118, 40, -84, 62, -30, 64).C(30, 66, 96, 52, 122, 0)
        let fluke = StagePen().M(-7, 0).C(-9, 24, -5, 36, -2, 46).C(-12, 60, -30, 68, -46, 62).C(-34, 56, -22, 50, 0, 58).C(22, 50, 34, 56, 46, 62).C(30, 68, 12, 60, 2, 46)
            .C(5, 36, 9, 24, 7, 0)
        let spout = StagePen().M(-3, 0).C(-4, 30, -10, 46, -26, 58).C(-30, 66, -20, 68, -16, 62).C(-12, 72, -2, 72, 0, 62).C(2, 72, 12, 72, 16, 62).C(20, 68, 30, 66, 26, 58)
            .C(10, 46, 4, 30, 3, 0)
        let rand = makeRand(6)
        // In the order the web makes them: the body's paint draws from `rand`.
        let bodyCard = stageCard(w: 250, h: 68, pen: body, base: "#3d4f63") { g in
            wash(g, -125, 0, 250, 68, ["#1f2c3c", "#3d4f63", "#6f8296"])
            fill(g, "#c9cfc9", StagePen().M(-120, 0).C(-110, 16, -60, 20, -10, 0).L(-120, 0))
            for i in 0..<9 { let k = Double(i); line(g, "rgba(210,216,210,0.5)", 0.5, [[-112 + k * 9, 1], [-96 + k * 9, 13 - k]]) }
            dot(g, "#0c1016", -84, 26, 2.2); dot(g, "#e8e8e0", -84.6, 26.7, 0.6); line(g, "#141c26", 0.9, [[-118, 16], [-100, 18], [-80, 15]])
            for _ in 0..<16 {
                let x = -60 + rand() * 150
                let y = 30 + rand() * 26
                let r = 0.6 + rand() * 1.2
                dot(g, "rgba(214,214,200,0.55)", x, y, r)
            }
            brush(g, rand, -110, 20, 220, 40, "rgba(160,180,200,0.18)", 60)
        }
        let flukeCard = stageCard(w: 96, h: 70, pen: fluke, base: "#34455a") { g in
            wash(g, -48, 0, 96, 70, ["#1f2c3c", "#3d4f63", "#5d7088"])
            for i in -3...3 { let k = Double(i); line(g, "rgba(20,28,38,0.5)", 0.4, [[k * 1.6, 44], [k * 12, 60]]) }
        }
        let spoutCard = stageCard(w: 64, h: 74, pen: spout, base: "#e8f2f4", thick: 0.6) { g in
            wash(g, -32, 0, 64, 74, ["#9fc4d0", "#e8f2f4", "#ffffff"])
            for i in -4...4 { let k = Double(i); line(g, "rgba(120,170,190,0.5)", 0.4, [[k * 0.5, 4], [k * 5, 56]]) }
        }
        return Whale(body: bodyCard, fluke: flukeCard, spout: spoutCard)
    }

    static func dolphin() -> StageCard {
        let pen = StagePen().M(-27, 6).C(-18, 18, 6, 22, 22, 12).L(30, 10).L(23, 8).C(14, 2, -6, 2, -18, 6).L(-25, 0).L(-24, 6).L(-30, 10).L(-27, 6).M(-2, 18).L(-6, 28).L(6, 18)
        return stageCard(w: 64, h: 30, pen: pen, base: "#51708a", ppm: 6, thick: 0.8) { g in
            wash(g, -32, 0, 64, 30, ["#d6dcd8", "#51708a", "#31485c"]); dot(g, "#0d1218", 17, 12.6, 0.8); line(g, "#1c2a38", 0.5, [[21, 10], [27, 10]])
        }
    }

    /// A firework's burst, in one of three colours.
    static func burst(_ colour: String) -> StageCard {
        let pen = StagePen(), n = 14
        for i in 0..<(n * 2) {
            let a = Double(i) / Double(n * 2) * TAU2, r: Double = i % 2 != 0 ? 9 : (i % 4 != 0 ? 34 : 44)
            if i > 0 { pen.L(cos(a) * r, 46 + sin(a) * r) } else { pen.M(cos(a) * r, 46 + sin(a) * r) }
        }
        for i in 0..<n { let a = (Double(i) + 0.5) / Double(n) * TAU2; pen.circle(cos(a) * 42, 46 + sin(a) * 42, 2.2, 8) }
        return stageCard(w: 96, h: 96, pen: pen, base: colour, thick: 0.6) { g in
            let b = g.createRadialGradient(0, 46, 2, 0, 46, 46); b.addColorStop(0, "#ffffff"); b.addColorStop(0.35, colour); b.addColorStop(1, "#fff3c0")
            g.fillStyle = .gradient(b); g.fillRect(-48, 0, 96, 96)
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // The house: proscenium, wings, borders, placards
    // ---------------------------------------------------------------------------------------------------------

    /// The proscenium: the painted front, `w` x `h` mm, with the stage opening cut out of it. `open` is
    /// (w, y0, y1) (mm): the opening's width and its bottom and top edges.
    static func proscenium(_ w: Double, _ h: Double, open: (w: Double, y0: Double, y1: Double)) -> StageCard {
        let pen = StagePen().rect(-w / 2, 0, w, h), a = open.w / 2, r = 34.0
        let holes = StagePen().M(-a, open.y0).L(-a, open.y1 - r).Q(-a, open.y1, -a + r, open.y1).L(a - r, open.y1).Q(a, open.y1, a, open.y1 - r).L(a, open.y0)
        let gold = "#c9a04a", deepGold = "#8a6524", red = "#7c1f1c", cream = "#e9dfc4"
        return stageCard(w: w, h: h, pen: pen, holes: holes, base: cream, ppm: 3.4, thick: 3) { g in
            wash(g, -w / 2, 0, w, h, ["#d8cba8", cream, "#f3ecd8"])
            // The base under the stage: a red dado with gilt panels.
            wash(g, -w / 2, 0, w, open.y0 - 6, ["#4a1210", red, "#93302a"])
            fill(g, gold, StagePen().rect(-w / 2, open.y0 - 6, w, 3)); fill(g, deepGold, StagePen().rect(-w / 2, open.y0 - 3.4, w, 0.8))
            var px = -w / 2 + 12
            while px < w / 2 - 40 {
                g.strokeStyle = .css(gold); g.lineWidth = 0.9; g.strokeRect(px, 6, 54, open.y0 - 18)
                g.strokeStyle = .css(deepGold); g.lineWidth = 0.4; g.strokeRect(px + 2, 8, 50, open.y0 - 22)
                px += 66
            }
            // A column either side of the opening: fluted shaft, base and capital.
            for s in [-1.0, 1.0] {
                let cx = s * (a + (w / 2 - a) / 2), cw = min(30, (w / 2 - a) * 0.62)
                wash(g, cx - cw / 2, open.y0, cw, open.y1 - open.y0 - 26, ["#a89872", "#f6f0dc", "#fffaf0", "#cfc3a0", "#9a8a66"], true)
                for k in -3...3 { let x = cx + Double(k) * cw / 8; line(g, "rgba(110,92,58,0.45)", 0.5, [[x, open.y0 + 8], [x, open.y1 - 30]]) }
                fill(g, gold, StagePen().rect(cx - cw / 2 - 3, open.y0, cw + 6, 7)); fill(g, deepGold, StagePen().rect(cx - cw / 2 - 3, open.y0 + 6.2, cw + 6, 0.9))
                fill(g, gold, StagePen().poly([[cx - cw / 2 - 1, open.y1 - 26], [cx + cw / 2 + 1, open.y1 - 26], [cx + cw / 2 + 6, open.y1 - 12], [cx - cw / 2 - 6, open.y1 - 12]]))
                for t in [-1.0, 1.0] {
                    g.strokeStyle = .css(deepGold); g.lineWidth = 0.8; g.beginPath(); g.arc(cx + t * (cw / 2 + 1.5), open.y1 - 17, 3.4, 0, TAU2 * 0.8); g.stroke()
                }
                for k in -2...2 { let kk = Double(k); line(g, deepGold, 0.5, [[cx + kk * cw / 6, open.y1 - 25], [cx + kk * cw / 5, open.y1 - 14]]) }
            }
            // The frame round the opening.
            func frame(_ off: Double, _ width: Double, _ colour: String) {
                g.strokeStyle = .css(colour); g.lineWidth = width; g.beginPath(); g.moveTo(-a - off, open.y0); g.lineTo(-a - off, open.y1 - r)
                g.quadraticCurveTo(-a - off, open.y1 + off, -a + r, open.y1 + off); g.lineTo(a - r, open.y1 + off)
                g.quadraticCurveTo(a + off, open.y1 + off, a + off, open.y1 - r); g.lineTo(a + off, open.y0); g.stroke()
            }
            frame(2.2, 4.4, gold); frame(0.5, 0.7, deepGold); frame(4.6, 0.6, deepGold); frame(6.6, 1.6, red)
            // The entablature: a red frieze with gilt swags, and the cartouche with the piece's name.
            let top = open.y1 + 9
            wash(g, -w / 2, top, w, h - top, ["#93302a", red, "#4a1210"])
            fill(g, gold, StagePen().rect(-w / 2, top, w, 2.4)); fill(g, gold, StagePen().rect(-w / 2, h - 4, w, 4))
            var x = -w / 2 + 6
            while x < w / 2 - 20 {
                if abs(x + 22) < 108 { x += 44; continue }
                g.strokeStyle = .css(gold); g.lineWidth = 1.2; g.beginPath(); g.moveTo(x, h - 6); g.quadraticCurveTo(x + 22, top + 2, x + 44, h - 6); g.stroke()
                dot(g, gold, x, h - 7, 1.6)
                g.strokeStyle = .css(deepGold); g.lineWidth = 0.4; g.beginPath(); g.moveTo(x + 3, h - 8); g.quadraticCurveTo(x + 22, top + 6, x + 41, h - 8); g.stroke()
                x += 44
            }
            let cy = (top + h) / 2 - 0.5, ch = (h - top) / 2 - 2.5
            g.fillStyle = .css(cream); g.beginPath(); g.ellipse(0, cy, 84, ch, 0, 0, TAU2); g.fill(); g.strokeStyle = .css(gold); g.lineWidth = 1.6; g.stroke()
            g.strokeStyle = .css(deepGold); g.lineWidth = 0.4; g.beginPath(); g.ellipse(0, cy, 80.5, ch - 2.6, 0, 0, TAU2); g.stroke()
            text(g, "THE VOYAGE OF THE PETREL", 0, cy + ch * 0.2, ch * 0.46, "#3a1512", 700); text(g, "a spectacle in five scenes", 0, cy - ch * 0.46, ch * 0.34, "#6b3a22", 400, "italic")
            for s in [-1.0, 1.0] {
                dot(g, gold, s * 90, cy, 2.6); g.strokeStyle = .css(gold); g.lineWidth = 1; g.beginPath()
                g.arc(s * 98, cy, 5, s > 0 ? -1.8 : 1.3, s > 0 ? 1.8 : 4.9); g.stroke()
            }
        }
    }

    /// A wing flat: a dark blue tormentor with gilt stars, `w` x `h` mm, its onstage edge cut in scallops. `side` is -1 or 1.
    static func wing(_ w: Double, _ h: Double, _ sideI: Int) -> StageCard {
        let side = Double(sideI)
        let pen = StagePen().M(-side * w / 2, 0).L(-side * w / 2, h)
        pen.L(side * w / 2, h)
        var y = h
        while y > 0.5 { pen.Q(side * (w / 2 - 9), y - h / 18, side * w / 2, max(0, y - h / 9)); y -= h / 9 }
        let rand = makeRand(sideI + 5)
        return stageCard(w: w + 2, h: h, pen: pen, base: "#1c2a4a") { g in
            wash(g, -w / 2, 0, w, h, ["#101a30", "#22345c", "#16223e"], true)
            for _ in 0..<26 {
                let x = -w / 2 + rand() * w * 0.85 + (side > 0 ? 0 : w * 0.1)
                let y = rand() * h
                let r = 0.5 + rand() * 0.9
                dot(g, "#d7b45a", x, y, r)
            }
            var y = h / 18
            while y < h { line(g, "rgba(215,180,90,0.6)", 0.6, [[side * (w / 2 - 12), y - 10], [side * (w / 2 - 14), y], [side * (w / 2 - 12), y + 10]]); y += h / 9 }
        }
    }

    /// A border: a strip of painted cloth hung across the top, scalloped along its foot.
    static func border(_ w: Double, _ h: Double) -> StageCard {
        let pen = StagePen().M(-w / 2, h).L(w / 2, h).L(w / 2, 8)
        var x = w / 2
        while x > -w / 2 + 1 { pen.Q(x - w / 24, -6, max(-w / 2, x - w / 12), 8); x -= w / 12 }
        return stageCard(w: w, h: h + 2, pen: pen, base: "#22345c") { g in
            wash(g, -w / 2, 0, w, h, ["#16223e", "#22345c", "#101a30"]); fill(g, "#c9a04a", StagePen().rect(-w / 2, h - 3, w, 1))
            var x = -w / 2 + w / 24
            while x < w / 2 { dot(g, "#c9a04a", x, 6, 1.5); line(g, "#c9a04a", 0.5, [[x, 4.5], [x, 0.5]]); x += w / 12 }
        }
    }

    /// The placard that stands at the foot of the stage and names the scene.
    static func placard(_ numeral: String, _ title: String) -> StageCard {
        let pen = StagePen().M(-34, 0).L(-34, 30).Q(0, 37, 34, 30).L(34, 0)
        return stageCard(w: 70, h: 38, pen: pen, base: "#efe6cf", ppm: 8) { g in
            g.strokeStyle = "#7c1f1c"; g.lineWidth = 0.9; g.strokeRect(-31, 3, 62, 25); g.strokeStyle = "#c9a04a"; g.lineWidth = 0.4; g.strokeRect(-29.6, 4.4, 59.2, 22.2)
            text(g, "SCENE \(numeral)", 0, 21.5, 5.2, "#7c1f1c", 700); text(g, title, 0, 12, title.count > 10 ? 7 : 8.4, "#2a1c14", 700, "italic")
        }
    }
}
