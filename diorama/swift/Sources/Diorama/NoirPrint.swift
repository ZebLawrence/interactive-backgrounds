import Foundation

// Diorama — everything in the office that is printed, written, painted on glass or seen as a shadow (noirprint.js).
//
// The rule is the computer's: what is flat is a texture. Here that is most of the story. The pinboard is one
// painting per night (cork, photographs, clippings, notes, string and pins), the frosted glass of the door is
// repainted whenever somebody stands behind it, and the building across the street is a painting with a second
// one, of its lit windows and its sign, laid over it.
//
// Every name is invented.

/// pcboard.js's `makeRand`: mulberry32 (the engine's `Seeded`), with its `range` and `pick`. In doubles, as the
/// web has them, so the paintings and the scattered things come out where the web's do.
final class NoirRand {
    private let s: Seeded
    init(_ seed: Int) { s = Seeded(seed) }
    func callAsFunction() -> Double { s.next() }
    func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * s.next() }
    func pick<T>(_ arr: [T]) -> T { arr[Int((s.next() * Double(arr.count)).rounded(.down))] }
    /// The same numbers as Floats, for geometry.
    var f: Float { Float(s.next()) }
    func rangeF(_ lo: Double, _ hi: Double) -> Float { Float(range(lo, hi)) }
}

private let SERIF = "Georgia, \"Times New Roman\", serif"
private let HAND = "\"Bradley Hand\", \"Segoe Print\", \"Marker Felt\", \"Comic Sans MS\", cursive"
private let TYPE = "\"Courier New\", Courier, monospace"

private func noirCanvas(_ w: Int, _ h: Int) -> (Canvas, Ctx2D) { let c = Canvas(w, h); return (c, c.context2D) }
private func texture(_ c: Canvas) -> Tex { Tex(c, srgb: true) }
private func text(_ g: Ctx2D, _ s: String, _ x: Double, _ y: Double, _ font: String, _ colour: String, _ align: Ctx2D.Align = .center) {
    g.font = font; g.fillStyle = .css(colour); g.textAlign = align; g.textBaseline = .middle; g.fillText(s, x, y)
}

enum NoirPrint {
    // ---------------------------------------------------------------------------------------------------------
    // People, as shapes
    // ---------------------------------------------------------------------------------------------------------

    private struct Build { let sh: Double, head: Double; let hat: String?; let h: Double }
    private static let PEOPLE: [String: Build] = [
        "client": Build(sh: 0.19, head: 0.092, hat: "wide", h: 1.7),
        "heavy": Build(sh: 0.28, head: 0.112, hat: "bowler", h: 1.88),
        "passer": Build(sh: 0.22, head: 0.1, hat: "fedora", h: 1.78),
        "cop": Build(sh: 0.24, head: 0.1, hat: "cap", h: 1.83),
        "finch": Build(sh: 0.2, head: 0.098, hat: nil, h: 1.7),
    ]

    /**
     * Fills the outline of somebody seen from in front: body, head and hat. `cx` and `floor` are canvas pixels,
     * `k` pixels to the metre, `bend` 0..1 stoops them.
     */
    static func person(_ g: Ctx2D, _ kind: String, _ cx: Double, _ floor: Double, _ k: Double, _ bend: Double = 0) {
        guard let P = PEOPLE[kind] else { return }
        func X(_ m: Double) -> Double { cx + m * k }
        func Y(_ m: Double) -> Double { floor - m * k }
        let top = P.h - bend * 0.6, chin = top - 0.24, sh = chin - 0.07
        g.beginPath()
        g.moveTo(X(-P.sh * 0.9), Y(0)); g.lineTo(X(-P.sh), Y(sh - 0.28))
        g.quadraticCurveTo(X(-P.sh), Y(sh), X(-0.075), Y(sh + 0.035))
        g.lineTo(X(-0.055), Y(chin)); g.lineTo(X(0.055), Y(chin)); g.lineTo(X(0.075), Y(sh + 0.035))
        g.quadraticCurveTo(X(P.sh), Y(sh), X(P.sh), Y(sh - 0.28)); g.lineTo(X(P.sh * 0.9), Y(0))
        g.closePath(); g.fill()
        g.beginPath(); g.ellipse(X(0), Y(top - 0.125), P.head * 0.84 * k, 0.125 * k, 0, 0, 7); g.fill()
        func el(_ x: Double, _ y: Double, _ rx: Double, _ ry: Double) { g.beginPath(); g.ellipse(X(x), Y(y), rx * k, ry * k, 0, 0, 7); g.fill() }
        if P.hat == "wide" { el(0, chin + 0.04, 0.11, 0.11); el(0, top - 0.045, 0.27, 0.034); el(0, top + 0.005, 0.1, 0.07) }
        else if P.hat == "bowler" { el(0, top - 0.05, 0.155, 0.022); g.beginPath(); g.ellipse(X(0), Y(top - 0.05), 0.108 * k, 0.12 * k, 0, .pi, 0); g.fill() }
        else if P.hat == "fedora" {
            el(0, top - 0.05, 0.175, 0.026)
            g.beginPath(); g.moveTo(X(-0.1), Y(top - 0.05)); g.lineTo(X(-0.088), Y(top + 0.07)); g.quadraticCurveTo(X(0), Y(top + 0.04), X(0.088), Y(top + 0.07))
            g.lineTo(X(0.1), Y(top - 0.05)); g.closePath(); g.fill()
        } else if P.hat == "cap" { g.fillRect(X(-0.1), Y(top + 0.01), 0.2 * k, 0.07 * k); el(0, top + 0.02, 0.135, 0.045); el(0, top - 0.055, 0.115, 0.018) }
    }

    // ---------------------------------------------------------------------------------------------------------
    // The door's frosted glass
    // ---------------------------------------------------------------------------------------------------------

    /// The pane is this big, and its bottom edge is this far above the floor (metres).
    static let PANE = (w: 0.62, h: 0.95, y: 1.0)

    /// Somebody behind the glass: `x` metres from the pane's centre, `near` 0 far down the corridor .. 1 at the
    /// glass, `bend` stoops them, `fist` 0..1 a hand raised to knock.
    struct Figure {
        var kind: String
        var x: Double
        var near: Double
        var bend = 0.0
        var fist = 0.0
    }

    /**
     * The frosted pane as seen from inside the office: the corridor's light, the lettering (painted on the far
     * side, so it reads backwards), and whoever is standing out there, as a shadow that sharpens as they come
     * up to the glass.
     */
    final class DoorGlass {
        let canvas: Canvas
        private let g: Ctx2D
        private let k: Double
        let texture: Tex
        private let frost: Canvas
        var damage = 0
        var light = 1.0

        init() {
            (canvas, g) = noirCanvas(416, 640)
            k = Double(canvas.height) / PANE.h
            // The frost: a coarse mottle and a fine grain, painted once.
            let (n, ng) = noirCanvas(416, 640), rand = NoirRand(11)
            var img = ng.createImageData(416, 640)
            for i in stride(from: 0, to: img.data.count, by: 4) {
                let v = UInt8(clamp((rand() * 255).rounded(), 0, 255))
                img.data[i] = v; img.data[i + 1] = v; img.data[i + 2] = v; img.data[i + 3] = 26
            }
            ng.putImageData(img, 0, 0)
            ng.globalCompositeOperation = "source-over"
            for _ in 0..<2600 {
                let warm = rand() < 0.5, a = 0.015 + rand() * 0.03
                ng.fillStyle = .color(warm ? RGBA.bytes(255, 240, 200, a) : RGBA.bytes(60, 30, 0, a))
                let x = rand() * 416, y = rand() * 640, rx = 2 + rand() * 7, ry = 2 + rand() * 9, rot = rand() * 3
                ng.beginPath(); ng.ellipse(x, y, rx, ry, rot, 0, 7); ng.fill()
            }
            frost = n
            texture = Tex(canvas, srgb: true)
            draw([])
        }

        /**
         * `figures`: who is out there. `damage`: 0 whole, 1 a bullet hole, 2 the hole taped over.
         * `light`: the corridor's lamp, 0..1.
         */
        func draw(_ figures: [Figure], _ damage: Int? = nil, _ light: Double? = nil) {
            let damage = damage ?? self.damage, light = light ?? self.light
            let W = Double(canvas.width), H = Double(canvas.height)
            self.damage = damage; self.light = light
            let bg = g.createLinearGradient(0, 0, 0, H)
            func lv(_ r: Double, _ gr: Double, _ b: Double) -> RGBA { RGBA.bytes((r * light).rounded(), (gr * light).rounded(), (b * light).rounded()) }
            bg.addColorStop(0, lv(255, 214, 138)); bg.addColorStop(0.55, lv(226, 168, 88)); bg.addColorStop(1, lv(168, 108, 46))
            g.fillStyle = .gradient(bg); g.fillRect(0, 0, W, H)
            let floor = H + PANE.y * k
            for f in figures {
                let blur = 3 + 34 * (1 - f.near), grow = 1 + 0.22 * (1 - f.near)
                g.save()
                g.shadowColor = "rgba(34,18,6,\(0.5 + 0.42 * f.near))"; g.shadowBlur = blur; g.shadowOffsetX = 3000; g.fillStyle = "#000"
                person(g, f.kind, W / 2 + f.x * k * grow - 3000, floor + (grow - 1) * 1.3 * k, k * grow, f.bend)
                if f.fist > 0 { g.shadowBlur = 3; g.beginPath(); g.arc(W / 2 + (f.x + 0.2) * k - 3000, floor - (1.36 + 0.14 * f.fist) * k, 0.05 * k, 0, 7); g.fill() }
                g.restore()
            }
            // The lettering, backwards.
            g.save(); g.translate(W, 0); g.scale(-1, 1)
            let ink = "rgba(38,22,8,0.9)"
            g.letterSpacing = 5
            text(g, "M. QUILL", W / 2, H * 0.3, "700 62px \(SERIF)", ink)
            g.fillStyle = .css(ink); g.fillRect(W * 0.2, H * 0.375, W * 0.6, 3)
            g.letterSpacing = 7
            text(g, "PRIVATE", W / 2, H * 0.445, "700 36px \(SERIF)", ink)
            g.letterSpacing = 2
            text(g, "INVESTIGATIONS", W / 2, H * 0.525, "700 36px \(SERIF)", ink)
            g.letterSpacing = 4
            text(g, "ROOM 204", W / 2, H * 0.62, "400 24px \(SERIF)", ink)
            g.restore(); g.letterSpacing = 0
            g.drawImage(frost, 0, 0)
            if damage != 0 {
                let hx = W * 0.6, hy = H * 0.36, rand = NoirRand(5)
                g.strokeStyle = "rgba(255,250,235,0.75)"; g.lineWidth = 1.3
                for i in 0..<13 {
                    let a = Double(i) / 13 * .pi * 2 + rand() * 0.3
                    var x = hx, y = hy
                    g.beginPath(); g.moveTo(x, y)
                    var s = 0.0
                    let len = 40 + rand() * 150
                    while s < len {
                        x += cos(a + (rand() - 0.5) * 0.5) * 16; y += sin(a + (rand() - 0.5) * 0.5) * 16; g.lineTo(x, y)
                        s += 16
                    }
                    g.stroke()
                }
                g.strokeStyle = "rgba(255,250,235,0.5)"
                for r in [22.0, 46.0] {
                    g.beginPath()
                    for i in 0...13 {
                        let a = Double(i) / 13 * .pi * 2
                        let px = hx + cos(a) * r * (0.8 + rand() * 0.4), py = hy + sin(a) * r * (0.8 + rand() * 0.4)
                        g.lineTo(px, py)
                    }
                    g.stroke()
                }
                g.fillStyle = "#fff3d0"; g.beginPath(); g.arc(hx, hy, 6, 0, 7); g.fill()
                if damage == 2 { // brown paper tape, criss-crossed
                    g.fillStyle = "rgba(122,88,48,0.93)"
                    for a in [0.5, -0.6, 1.7] { g.save(); g.translate(hx, hy); g.rotate(a); g.fillRect(-92, -15, 184, 30); g.restore() }
                }
            }
            texture.update(canvas, srgb: true)
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // Paper
    // ---------------------------------------------------------------------------------------------------------

    /// Rows of grey strokes that stand for body type.
    private static func columns(_ g: Ctx2D, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ cols: Int, _ rand: NoirRand, _ size: Double = 7) {
        let cw = w / Double(cols)
        g.fillStyle = "rgba(40,36,30,0.55)"
        for c in 0..<cols {
            var yy = y
            while yy < y + h {
                var xx = x + Double(c) * cw + 3
                let end = x + Double(c + 1) * cw - 5
                while xx < end { let len = min(end - xx, size * (1 + rand() * 5)); g.fillRect(xx, yy, len, size * 0.55); xx += len + size * 0.7 }
                yy += size * 1.5
            }
        }
    }

    /// A photograph: a grey studio backdrop, somebody (or something) in front of it, and a white border.
    private static func photograph(_ g: Ctx2D, _ w: Double, _ h: Double, _ what: String, _ rand: NoirRand) {
        g.fillStyle = "#e9e6dc"; g.fillRect(0, 0, w, h)
        let m = w * 0.06, iw = w - 2 * m, ih = h - 2 * m - h * 0.06
        g.save(); g.beginPath(); g.rect(m, m, iw, ih); g.clip()
        let bg = g.createRadialGradient(w / 2, h * 0.4, 0, w / 2, h * 0.4, w * 0.8)
        bg.addColorStop(0, "#c9c5ba"); bg.addColorStop(1, "#6f6c64"); g.fillStyle = .gradient(bg); g.fillRect(0, 0, w, h)
        if PEOPLE[what] != nil { g.fillStyle = "#211f1c"; person(g, what, w / 2, m + ih + 1.18 * (ih / 0.75), ih / 0.75) }
        else if what == "shop" {
            g.fillStyle = "#5b5852"; g.fillRect(m, m + ih * 0.2, iw, ih)
            g.fillStyle = "#23221f"; g.fillRect(m + iw * 0.1, m + ih * 0.42, iw * 0.5, ih * 0.5); g.fillRect(m + iw * 0.68, m + ih * 0.42, iw * 0.2, ih * 0.6)
            g.fillStyle = "#16150f"; g.fillRect(m, m + ih * 0.2, iw, ih * 0.16)
            text(g, "FINCH & SON", w / 2, m + ih * 0.28, "700 \(ih * 0.1)px \(SERIF)", "#d8d2bf")
            text(g, "JEWELLERS", w / 2, m + ih * 0.5, "400 \(ih * 0.05)px \(SERIF)", "#aaa594")
        } else if what == "gem" {
            g.strokeStyle = "#e8e4d6"; g.lineWidth = 2
            let cx = w / 2, cy = m + ih * 0.5, r = iw * 0.3
            g.beginPath(); for i in 0...8 { let a = Double(i) * .pi / 4 + 0.39; g.lineTo(cx + cos(a) * r, cy + sin(a) * r * 0.8) }; g.stroke()
            g.beginPath(); for i in 0...8 { let a = Double(i) * .pi / 4 + 0.39; g.lineTo(cx + cos(a) * r * 0.55, cy + sin(a) * r * 0.44) }; g.stroke()
            for i in 0..<8 {
                let a = Double(i) * .pi / 4 + 0.39
                g.beginPath(); g.moveTo(cx + cos(a) * r, cy + sin(a) * r * 0.8); g.lineTo(cx + cos(a) * r * 0.55, cy + sin(a) * r * 0.44); g.stroke()
            }
        }
        // grain
        for _ in 0..<500 {
            let r: Double = rand() < 0.5 ? 255 : 0, gr: Double = rand() < 0.5 ? 255 : 0
            g.fillStyle = .color(RGBA.bytes(r, gr, 0, 0.035))
            let x = m + rand() * iw, y = m + rand() * ih
            g.fillRect(x, y, 2, 2)
        }
        g.restore()
    }

    private static func clipping(_ g: Ctx2D, _ w: Double, _ h: Double, _ head: String, _ sub: String, _ rand: NoirRand) {
        g.fillStyle = "#d9d0b8"; g.fillRect(0, 0, w, h)
        g.fillStyle = "#1e1b16"; g.fillRect(w * 0.05, h * 0.06, w * 0.9, 2)
        let lines = head.components(separatedBy: "\n"), fs = h * (lines.count > 1 ? 0.15 : 0.19)
        for (i, l) in lines.enumerated() { text(g, l, w / 2, h * 0.17 + Double(i) * fs * 1.05, "900 \(fs)px \(SERIF)", "#1b1814") }
        let y = h * 0.17 + Double(lines.count) * fs * 1.05
        text(g, sub, w / 2, y, "italic 400 \(h * 0.07)px \(SERIF)", "#2d2922")
        columns(g, w * 0.05, y + h * 0.08, w * 0.9, h - y - h * 0.14, 3, rand, max(3, h * 0.022))
    }

    /// The front page, to stand folded against the lamp.
    static func newspaper(_ head: String, _ sub: String, _ who: String) -> Tex {
        let (c, g) = noirCanvas(1024, 800), rand = NoirRand(head.count)
        g.fillStyle = "#d6cdb4"; g.fillRect(0, 0, 1024, 800)
        text(g, "The City Ledger", 512, 62, "italic 900 84px \(SERIF)", "#191612")
        g.fillStyle = "#191612"; g.fillRect(40, 112, 944, 4); g.fillRect(40, 146, 944, 2)
        text(g, "NOVEMBER 1947", 60, 131, "700 18px \(SERIF)", "#191612", .left); text(g, "FINAL EDITION  ·  FIVE CENTS", 964, 131, "700 18px \(SERIF)", "#191612", .right)
        g.letterSpacing = -2
        let lines = head.components(separatedBy: "\n")
        for (i, l) in lines.enumerated() { text(g, l, 512, 232 + Double(i) * 138, "900 \(l.count > 13 ? 124 : 148)px \(SERIF)", "#14110d") }
        g.letterSpacing = 0
        let y = 232 + Double(lines.count) * 138 - 50
        text(g, sub, 512, y + 22, "italic 700 38px \(SERIF)", "#221e18")
        g.fillRect(40, y + 54, 944, 2)
        g.save(); g.translate(60, y + 76); photograph(g, 300, 800 - y - 100, who, rand); g.restore()
        columns(g, 390, y + 76, 594, 800 - y - 100, 3, rand, 9)
        for _ in 0..<3000 {
            g.fillStyle = .color(RGBA.bytes(90, 70, 30, rand() * 0.05))
            let x = rand() * 1024, yy = rand() * 800
            g.fillRect(x, yy, 3, 3)
        }
        return texture(c)
    }

    /// A note in a heavy hand.
    static func note(_ lines: [String], w: Int = 512, h: Int = 320, paper: String = "#e6dfc8", ink: String = "#7c1410", font: String? = nil, size: Double = 0.3) -> Tex {
        let (c, g) = noirCanvas(w, h), W = Double(w), H = Double(h)
        g.fillStyle = .css(paper); g.fillRect(0, 0, W, H)
        for (i, l) in lines.enumerated() {
            text(g, l, W / 2, H * (0.5 + (Double(i) - Double(lines.count - 1) / 2) * size * 1.1), "900 \(H * size)px \(font ?? HAND)", ink)
        }
        return texture(c)
    }

    static func calendar(_ day: String, _ date: Int) -> Tex {
        let (c, g) = noirCanvas(300, 420)
        g.fillStyle = "#e9e3d0"; g.fillRect(0, 0, 300, 420)
        g.fillStyle = "#8a1c14"; g.fillRect(0, 0, 300, 84)
        text(g, "NOVEMBER", 150, 44, "700 40px \(SERIF)", "#f1e9d6")
        text(g, String(date), 150, 220, "900 230px \(SERIF)", "#1b1814")
        text(g, ["MON": "MONDAY", "TUE": "TUESDAY", "WED": "WEDNESDAY", "THU": "THURSDAY"][day] ?? "", 150, 366, "700 40px \(SERIF)", "#1b1814")
        text(g, "1947  ·  HARLAND COAL & ICE", 150, 404, "400 14px \(SERIF)", "#4a443a")
        return texture(c)
    }

    static func clockFace() -> Tex {
        let (c, g) = noirCanvas(512, 512)
        g.fillStyle = "#ece6d4"; g.beginPath(); g.arc(256, 256, 256, 0, 7); g.fill()
        for i in 0..<60 {
            let a = Double(i) * .pi / 30, five = i % 5 == 0
            g.save(); g.translate(256, 256); g.rotate(a); g.fillStyle = "#1b1814"; g.fillRect(-(five ? 4 : 1.5), -244, five ? 8 : 3, five ? 26 : 12); g.restore()
        }
        for i in 1...12 { let a = Double(i) * .pi / 6; text(g, String(i), 256 + sin(a) * 186, 258 - cos(a) * 186, "700 52px \(SERIF)", "#1b1814") }
        text(g, "REGENT", 256, 180, "700 22px \(SERIF)", "#3a352c"); text(g, "ELECTRIC", 256, 346, "400 15px \(SERIF)", "#5a5346")
        return texture(c)
    }

    static func nameplate() -> Tex {
        let (c, g) = noirCanvas(512, 96)
        let b = g.createLinearGradient(0, 0, 0, 96); b.addColorStop(0, "#d7b56a"); b.addColorStop(0.5, "#b08a3e"); b.addColorStop(1, "#8a6a2a")
        g.fillStyle = .gradient(b); g.fillRect(0, 0, 512, 96)
        g.letterSpacing = 10; text(g, "M. QUILL", 262, 50, "700 54px \(SERIF)", "#1d1608"); g.letterSpacing = 0
        return texture(c)
    }

    static func licence() -> Tex {
        let (c, g) = noirCanvas(512, 400), rand = NoirRand(3)
        g.fillStyle = "#e8e0c6"; g.fillRect(0, 0, 512, 400)
        g.strokeStyle = "#5b4a22"; g.lineWidth = 6; g.strokeRect(20, 20, 472, 360); g.lineWidth = 2; g.strokeRect(32, 32, 448, 336)
        text(g, "State Board of Licence", 256, 84, "italic 700 36px \(SERIF)", "#2a2416")
        text(g, "PRIVATE INVESTIGATOR", 256, 142, "900 30px \(SERIF)", "#2a2416")
        text(g, "Marian Quill", 256, 206, "italic 700 44px \(SERIF)", "#15120c")
        columns(g, 80, 250, 350, 60, 1, rand, 8)
        g.fillStyle = "#9c2b1c"; g.beginPath(); g.arc(410, 318, 34, 0, 7); g.fill()
        text(g, "No. 4471", 120, 330, "700 22px \(TYPE)", "#2a2416")
        return texture(c)
    }

    static func folderStamp() -> Tex {
        let (c, g) = noirCanvas(512, 380)
        g.fillStyle = "#c9a868"; g.fillRect(0, 0, 512, 380)
        text(g, "FINCH, A.  —  No. 212", 40, 50, "700 26px \(TYPE)", "#2c2414", .left)
        g.save(); g.translate(256, 210); g.rotate(-0.2)
        g.strokeStyle = "rgba(160,22,16,0.9)"; g.lineWidth = 9; g.strokeRect(-200, -62, 400, 124)
        text(g, "CASE CLOSED", 0, 4, "900 58px \(SERIF)", "rgba(160,22,16,0.9)")
        g.restore()
        return texture(c)
    }

    // ---------------------------------------------------------------------------------------------------------
    // The pinboard, one painting per night
    // ---------------------------------------------------------------------------------------------------------

    /// The board is this big (metres); the painting is 1.2 pixels to the millimetre.
    static let BOARD_SIZE = (w: 1.36, h: 1.0)

    private struct Pin { var x: Double, y: Double; var colour: String }
    private struct Slip {
        var font: String?
        var size: Double?
        var lead: Double?
        var ink: String?
        var paper: String?
        var pin: String?
        var weight: Int?
    }

    static func pinboard(_ chapter: Int) -> Tex {
        let W = 1632.0, H = 1200.0, (c, g) = noirCanvas(1632, 1200), rand = NoirRand(77)
        // Cork.
        g.fillStyle = "#9a7146"; g.fillRect(0, 0, W, H)
        for _ in 0..<26000 {
            let v = rand()
            g.fillStyle = .color(v < 0.5 ? RGBA.bytes(60, 36, 14, 0.1 + rand() * 0.25) : RGBA.bytes(214, 170, 112, 0.08 + rand() * 0.2))
            let x = rand() * W, y = rand() * H, w = 1 + rand() * 4, h = 1 + rand() * 3
            g.fillRect(x, y, w, h)
        }
        var pins: [Pin] = []
        /// A sheet pinned at its top centre: (x, y) its centre as fractions of the board, w/h in pixels. Returns the pin's place.
        @discardableResult func sheet(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ rot: Double, _ draw: (Ctx2D, Double, Double) -> Void,
                                      _ colour: String? = nil) -> Pin {
            g.save(); g.translate(x * W, y * H); g.rotate(rot)
            g.shadowColor = "rgba(20,10,0,0.5)"; g.shadowBlur = 14; g.shadowOffsetX = 5; g.shadowOffsetY = 8
            g.fillStyle = "#ddd"; g.fillRect(-w / 2, -h / 2, w, h)
            g.shadowColor = "transparent"; g.translate(-w / 2, -h / 2)
            g.save(); g.beginPath(); g.rect(0, 0, w, h); g.clip(); draw(g, w, h); g.restore()
            g.restore()
            let p = Pin(x: x * W + sin(rot) * (h / 2 - 9), y: y * H - cos(rot) * (h / 2 - 9), colour: colour ?? "#c0392b")
            pins.append(p)
            return p
        }
        @discardableResult func photo(_ x: Double, _ y: Double, _ s: Double, _ rot: Double, _ what: String, _ caption: String?) -> Pin {
            sheet(x, y, 190 * s, 240 * s, rot, { (gg: Ctx2D, w: Double, h: Double) -> Void in
                photograph(gg, w, h, what, rand)
                if let caption { text(gg, caption, w / 2, h * 0.93, "700 \(h * 0.075)px \(TYPE)", "#1c1a16") }
            })
        }
        @discardableResult func slip(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ rot: Double, _ lines: [String], _ o: Slip = Slip()) -> Pin {
            sheet(x, y, w, h, rot, { (gg: Ctx2D, ww: Double, hh: Double) -> Void in
                gg.fillStyle = .css(o.paper ?? "#e9e2c9"); gg.fillRect(0, 0, ww, hh)
                for (i, l) in lines.enumerated() {
                    var px = hh * (o.size ?? 0.22)
                    let weight: Int = o.weight ?? 700, family: String = o.font ?? HAND
                    func font() -> String { "\(weight) \(px)px \(family)" }
                    gg.font = font()
                    let measured: Double = gg.measureText(l).width
                    px *= min(1, ww * 0.88 / measured) // never wider than the slip
                    let lead: Double = o.lead ?? 0.3
                    let row: Double = Double(i) - Double(lines.count - 1) / 2
                    let ink: String = o.ink ?? "#1f2a52"
                    text(gg, l, ww / 2, hh * (0.56 + row * lead), font(), ink)
                }
            }, o.pin)
        }
        var strings: [(Pin, Pin)] = []
        func tie(_ a: Pin, _ b: Pin) { strings.append((a, b)) }

        // What is always on the board: the city, and the leavings of older cases.
        let map = sheet(0.5, 0.47, 620, 470, 0.01, { gg, w, h in
            gg.fillStyle = "#dcd6bd"; gg.fillRect(0, 0, w, h)
            gg.fillStyle = "#9db3b8"; gg.beginPath(); gg.moveTo(0, h * 0.78); gg.bezierCurveTo(w * 0.3, h * 0.62, w * 0.55, h * 0.95, w, h * 0.7); gg.lineTo(w, h); gg.lineTo(0, h); gg.fill()
            gg.strokeStyle = "#b9b199"; gg.lineWidth = 5
            for i in 1..<12 { let x = Double(i) * w / 12; gg.beginPath(); gg.moveTo(x + Double(i % 3) * 6, 0); gg.lineTo(x - 30, h); gg.stroke() }
            for i in 1..<9 { let y = Double(i) * h / 9; gg.beginPath(); gg.moveTo(0, y); gg.lineTo(w, y + 24); gg.stroke() }
            gg.strokeStyle = "#8f8669"; gg.lineWidth = 9; gg.beginPath(); gg.moveTo(0, h * 0.3); gg.lineTo(w, h * 0.52); gg.stroke()
            gg.beginPath(); gg.moveTo(w * 0.42, 0); gg.lineTo(w * 0.36, h); gg.stroke()
            gg.strokeStyle = "#3a342a"; gg.lineWidth = 3; gg.setLineDash([12, 6]); gg.beginPath(); gg.moveTo(0, h * 0.6); gg.lineTo(w, h * 0.44); gg.stroke(); gg.setLineDash([])
            text(gg, "CITY OF HARLAND", w * 0.74, h * 0.08, "700 22px \(SERIF)", "#3a342a"); text(gg, "Elevated Rly", w * 0.2, h * 0.53, "italic 400 15px \(SERIF)", "#3a342a")
            text(gg, "R I V E R   M E R E", w * 0.6, h * 0.92, "italic 400 16px \(SERIF)", "#4c6066")
        }, "#2c3e50")
        func mapAt(_ fx: Double, _ fy: Double) -> Pin { Pin(x: map.x - 310 + fx * 620, y: map.y + 16 + fy * 470, colour: "#f1c40f") }
        slip(0.09, 0.88, 200, 150, -0.07, ["LOST", "BISCUIT", "grey tabby · reward"], Slip(font: SERIF, size: 0.2, lead: 0.3, ink: "#2a2418", paper: "#d8c79a", pin: "#27ae60"))
        slip(0.92, 0.9, 170, 96, 0.06, ["rent due", "the 15th !!"], Slip(size: 0.3, lead: 0.42, ink: "#7c1410", pin: "#2980b9"))
        slip(0.9, 0.09, 190, 110, 0.04, ["M. QUILL", "Investigations · Rm 204"], Slip(font: SERIF, size: 0.24, lead: 0.4, ink: "#1c1a16", paper: "#efe9d6", pin: "#7f8c8d"))

        if chapter >= 1 {
            let finch = photo(0.1, 0.2, 1, -0.05, "finch", "A. FINCH")
            let shop = photo(0.11, 0.55, 0.95, 0.04, "shop", "the shop")
            let clip = sheet(0.33, 0.1, 300, 170, 0.03, { gg, w, h in clipping(gg, w, h, "JEWELLER\nVANISHES", "Harrow Sapphire gone from safe", rand) }, "#e67e22")
            let ticket = slip(0.3, 0.86, 200, 104, -0.04, ["PAWN  No. 4471", "one gold watch"], Slip(font: TYPE, size: 0.2, lead: 0.4, ink: "#2a2418", paper: "#e3b9a0"))
            let whereAt = mapAt(0.43, 0.36); pins.append(whereAt)
            if chapter < 3 { tie(finch, shop); tie(shop, whereAt); tie(clip, finch); tie(ticket, whereAt) }
            slip(0.5, 0.91, 300, 110, 0.03, ["WHO GAINS?"], Slip(size: 0.5, ink: "#7c1410"))

            if chapter >= 2 {
                let heavy = photo(0.88, 0.33, 1, 0.07, "heavy", "?? bowler")
                let hotel = slip(0.89, 0.68, 190, 120, -0.05, ["HOTEL", "ALBION"], Slip(font: SERIF, size: 0.3, lead: 0.36, ink: "#f3e7c2", paper: "#7c1410"))
                let gem = sheet(0.69, 0.1, 190, 150, -0.03, { gg, w, h in
                    photograph(gg, w, h * 0.9, "gem", rand); text(gg, "HARROW SAPPHIRE · 38 ct", w / 2, h * 0.9, "700 \(h * 0.075)px \(TYPE)", "#1c1a16")
                }, "#2980b9")
                let policy = slip(0.7, 0.9, 250, 130, 0.05, ["INSURED  $40,000", "policy in V.F.’s name", "signed 3 wks ago"], Slip(size: 0.2, lead: 0.3, ink: "#1f2a52", paper: "#f0e9a8"))
                let vera = photo(chapter == 3 ? 0.5 : 0.31, chapter == 3 ? 0.2 : 0.33, chapter == 3 ? 1.25 : 0.85, chapter == 3 ? 0 : -0.06, "client", "MRS V. FINCH")
                let where2 = mapAt(0.72, 0.5), where3 = mapAt(0.2, 0.2); pins.append(where2); pins.append(where3)
                if chapter == 2 { tie(heavy, hotel); tie(hotel, where2); tie(gem, clip); tie(policy, vera); tie(heavy, where3) }
                else {
                    // Thursday: every string ends at her.
                    for p in [finch, shop, clip, ticket, heavy, hotel, gem, policy, whereAt, where2] { tie(p, vera) }
                    g.strokeStyle = "rgba(170,20,14,0.9)"; g.lineWidth = 9; g.beginPath(); g.ellipse(vera.x, vera.y + 150, 170, 190, 0.1, 0.2, 6.6); g.stroke()
                    slip(0.5, 0.75, 380, 110, -0.02, ["she hired me to look", "everywhere else"], Slip(size: 0.3, lead: 0.4, ink: "#7c1410"))
                    slip(0.1, 0.36, 180, 60, -0.12, ["ALIVE · Rm 12, Albion"], Slip(size: 0.36, ink: "#7c1410", paper: "#f0e9a8"))
                    sheet(0.31, 0.4, 300, 170, -0.04, { gg, w, h in clipping(gg, w, h, "FINCH FOUND\nALIVE", "Wife held in sapphire plot", rand) }, "#e67e22")
                }
            }
        }
        // String, with the shadow it throws on the cork.
        for (a, b) in strings {
            g.lineCap = .round
            g.strokeStyle = "rgba(30,10,0,0.35)"; g.lineWidth = 7; g.beginPath(); g.moveTo(a.x + 4, a.y + 7); g.lineTo(b.x + 4, b.y + 7); g.stroke()
            g.strokeStyle = "#c21a12"; g.lineWidth = 5; g.beginPath(); g.moveTo(a.x, a.y); g.lineTo(b.x, b.y); g.stroke()
            g.strokeStyle = "rgba(255,140,120,0.5)"; g.lineWidth = 1; g.beginPath(); g.moveTo(a.x, a.y - 1); g.lineTo(b.x, b.y - 1); g.stroke()
        }
        for p in pins {
            g.fillStyle = "rgba(20,10,0,0.45)"; g.beginPath(); g.arc(p.x + 4, p.y + 6, 8, 0, 7); g.fill()
            g.fillStyle = .css(p.colour); g.beginPath(); g.arc(p.x, p.y, 8, 0, 7); g.fill()
            g.fillStyle = "rgba(255,255,255,0.6)"; g.beginPath(); g.arc(p.x - 2.5, p.y - 2.5, 2.5, 0, 7); g.fill()
        }
        return texture(c)
    }

    // ---------------------------------------------------------------------------------------------------------
    // Across the street
    // ---------------------------------------------------------------------------------------------------------

    /// The building opposite is this big (metres) and has this many windows.
    static let FACADE = (w: 18.0, h: 11.0, cols: 9, rows: 5)

    /// Its brick front and dark window openings, painted once.
    static func facade() -> Tex {
        let W = 1440.0, H = 880.0, (c, g) = noirCanvas(1440, 880), rand = NoirRand(21)
        g.fillStyle = "#4c3229"; g.fillRect(0, 0, W, H)
        var y = 0.0
        while y < H {
            var x = (y / 8).truncatingRemainder(dividingBy: 2) * 10
            while x < W {
                let r = 90 + rand() * 60, gr = 50 + rand() * 30, b = 38 + rand() * 20
                g.fillStyle = .color(RGBA.bytes(r, gr, b, 0.55)); g.fillRect(x, y, 18, 6)
                x += 20
            }
            y += 8
        }
        let cw = W / Double(FACADE.cols), rh = H / Double(FACADE.rows)
        for r in 0..<FACADE.rows {
            g.fillStyle = "#6d6252"; g.fillRect(0, Double(r) * rh + rh * 0.93, W, rh * 0.07)
            for col in 0..<FACADE.cols {
                let x = Double(col) * cw + cw * 0.24, y = Double(r) * rh + rh * 0.2, w = cw * 0.52, h = rh * 0.6
                g.fillStyle = "#7d7262"; g.fillRect(x - 8, y - 10, w + 16, h + 22)
                g.fillStyle = "#0d0f12"; g.fillRect(x, y, w, h)
                g.fillStyle = "#5c5346"; g.fillRect(x, y + h * 0.48, w, 5); g.fillRect(x + w / 2 - 2, y, 4, h)
            }
        }
        return texture(c)
    }

    /// The lights on that front: lit rooms, the hotel's sign, and now and then somebody at a window.
    final class FacadeLights {
        let canvas: Canvas
        private let g: Ctx2D
        let texture: Tex
        private var lit: [Int] = []
        private let spot: Int
        private(set) var sign = [true, true, true, true, true]
        private(set) var watcher = false

        init() {
            (canvas, g) = noirCanvas(1440, 880)
            let rand = NoirRand(4)
            let watch = 2 * FACADE.cols + 5 // the window the watcher uses: third floor, facing ours
            var rooms: [Int] = []
            for i in 0..<(FACADE.cols * FACADE.rows) where rand() < 0.22 { rooms.append(i) }
            spot = watch
            lit = rooms.filter { $0 != watch }
            texture = Tex(canvas, srgb: true)
            draw(false)
        }

        /// `watcher`: is somebody at the window. `sign`: which of the letters H O T E L are alight.
        func draw(_ watcher: Bool, _ sign: [Bool]? = nil) {
            let sign = sign ?? self.sign
            let W = 1440.0, H = 880.0, cw = W / Double(FACADE.cols), rh = H / Double(FACADE.rows)
            self.sign = sign; self.watcher = watcher
            g.globalCompositeOperation = "source-over"; g.fillStyle = "#000"; g.fillRect(0, 0, W, H)
            func pane(_ i: Int) -> (Double, Double, Double, Double) {
                let col = i % FACADE.cols, r = i / FACADE.cols
                return (Double(col) * cw + cw * 0.24, Double(r) * rh + rh * 0.2, cw * 0.52, rh * 0.6)
            }
            for i in lit {
                let (x, y, w, h) = pane(i), b = g.createLinearGradient(0, y, 0, y + h)
                b.addColorStop(0, "#e7b25c"); b.addColorStop(1, "#8f5d22"); g.fillStyle = .gradient(b); g.fillRect(x, y, w, h)
                g.fillStyle = "rgba(40,24,6,0.8)"; g.fillRect(x, y, w, h * (0.15 + Double(i * 37 % 10) / 22)) // a blind, part way down
                g.fillStyle = "#000"; g.fillRect(x, y + h * 0.48, w, 5); g.fillRect(x + w / 2 - 2, y, 4, h)
            }
            if watcher {
                let (x, y, w, h) = pane(spot)
                g.fillStyle = "#c9a56a"; g.fillRect(x, y, w, h)
                g.save(); g.beginPath(); g.rect(x, y, w, h); g.clip()
                g.fillStyle = "#0b0906"; person(g, "passer", x + w * 0.5, y + h + 0.95 * (h / 1.1), h / 1.1)
                g.fillStyle = "#fff"
                for s in [-1.0, 1.0] { g.beginPath(); g.arc(x + w * 0.5 + s * 7, y + h * 0.3, 3.2, 0, 7); g.fill() } // binoculars, catching the light
                g.restore()
            }
            // The sign: a blade down the corner of the building, one letter to a box.
            let sx = W * 0.5345, sy = H * 0.1, sw = 58.0, sh = 96.0 // between two columns of windows, opposite ours
            g.fillStyle = "#0a0506"; g.fillRect(sx - 8, sy - 10, sw + 16, sh * 5 + 20)
            for (i, ch) in "HOTEL".enumerated() {
                let on = sign[i]
                g.save()
                if on { g.shadowColor = "#ff2a3c"; g.shadowBlur = 26 }
                g.strokeStyle = on ? "#ff6a70" : "#2a1416"; g.lineWidth = on ? 7 : 5; g.lineJoin = .round
                g.font = "700 70px \"Helvetica Neue\", Arial, sans-serif"; g.textAlign = .center; g.textBaseline = .middle
                g.strokeText(String(ch), sx + sw / 2, sy + sh * (Double(i) + 0.52))
                if on { g.shadowBlur = 0; g.strokeStyle = "#ffe1e0"; g.lineWidth = 2; g.strokeText(String(ch), sx + sw / 2, sy + sh * (Double(i) + 0.52)) }
                g.restore()
            }
            texture.update(canvas, srgb: true)
        }
    }

    /// The elevated train's windows, to repeat along its side.
    static func trainWindows() -> Tex {
        let (c, g) = noirCanvas(512, 64)
        g.fillStyle = "#000"; g.fillRect(0, 0, 512, 64)
        for i in 0..<8 {
            if i == 3 { continue }
            let x = Double(i) * 64
            g.fillStyle = "#f2cf8a"; g.fillRect(x + 8, 10, 48, 44); g.fillStyle = "rgba(30,18,4,0.75)"
            if i % 3 == 1 { g.beginPath(); g.arc(x + 30, 44, 11, 0, 7); g.fill(); g.fillRect(x + 16, 50, 28, 6) }
        }
        return Tex(c, srgb: true, repeats: true) // wrapS = RepeatWrapping
    }
}
